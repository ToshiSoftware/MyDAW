# MyDAW External Command Control (AI Integration) Design

Written: 2026-12-19　Status: **Final (2026-12-19)**　Target version: V5.0 expected (not fixed)

## 1. Purpose and scope

### 1.1 Purpose

Make MyDAW's features **controllable by commands** from external programs, especially AI agents (Claude Code, Claude Desktop and others). Examples:

- "Create a new 120 BPM, 4/4 project with drum, bass and piano instrument tracks."
- "Put Cmaj7 → Am7 → Dm7 → G7 in half notes on the piano track, bars 5–8."
- "Insert MyChannelStrip and MyDeEsser on the vocal track and set Send A to -12 dB."
- "Export the whole mix and tell me its peak and loudness."

### 1.2 Scope

- **In**: project, transport, tracks, folders, buses, FX, audio clips, MIDI clips and notes (including the piano roll's adjustment functions), mixer, inserts and their parameters, volume automation, record preparation and recording, import and export, tempo, meter and metronome, punch and song range, view (zoom, panels), Undo/Redo, recordings maintenance, audio settings. Everything the menus and the mouse can do is covered (list in §5).
- **Out**: operations inside third-party plug-in GUIs (parameter values are covered in §5.9), in-progress drag state (previews, marquee). The **results** of drags (move, trim, fade) are replaced by commands that take the values directly.
- **Deferred**: the Windows version (ported once the Mac spec is settled, §9); letting the AI "hear" audio (until then the analysis commands in §5.14 return numbers).

## 2. Architecture

```
 AI client (Claude Code / Claude Desktop, etc.)
        │  MCP (stdio, JSON-RPC)
        ▼
 mydaw-mcp (small bundled executable, MyDAW.app/Contents/Helpers/)
        │  JSON-RPC 2.0 (Unix domain socket, newline-delimited)
        ▼
 MyDAW.app ── ControlServer ── CommandRegistry ── commands ── ProjectState / AudioEngineManager
```

| Part | Role |
|---|---|
| **ControlServer** (in app) | Accepts requests on the socket, runs the command on the main thread and returns the result. Started only when enabled in settings |
| **CommandRegistry** (in app) | Registers each command's name, parameter definition (JSON Schema), description, attributes (mutating / destructive / stopped-only, etc.) and handler. Calls the same `ProjectState` methods as the UI |
| **mydaw-mcp** (separate process) | The MCP server as seen by the AI client. It only turns MCP tool calls into socket requests and knows nothing about the DAW. It fetches the command list from MyDAW at startup |
| **mydawctl** (CLI mode of the same executable) | Called from a terminal, e.g. `mydaw-mcp call track.add '{"kind":"audio"}'`. For tests and scripts |

### 2.1 Why this shape

- **MCP**: major AI clients, starting with Claude Code and Claude Desktop, can use it as is, and the parameter definitions (JSON Schema) double as the explanation to the AI.
- **A relay process instead of MCP inside the app**: MCP stdio assumes the client launches the process, so it cannot attach to a running GUI app. With a relay, MyDAW can be already running or not yet running (§3.4), and the app is shielded from MCP spec changes.
- **Unix domain socket (not TCP)**: nothing goes on the network, so there is no firewall prompt and no outside connection. File permissions (0600) restrict it to the user. MyDAW is not sandboxed (`MyDAW.entitlements` has no `app-sandbox`), so there is no restriction.
- **Same methods as the UI**: Undo, engine sync and the unsaved-changes flag behave as for UI operations, and nothing is implemented twice. Where the UI has processing that cannot be called from outside, the dialog and the processing are separated when the command is written (§4.4).

## 3. Protocol

### 3.1 Socket

- Location: `~/Library/Application Support/MyDAW/control.sock` (mode 0600; a stale file is removed and recreated at startup)
- Format: JSON-RPC 2.0, one message per line (UTF-8, newline-delimited)
- Concurrent connections: allowed. Commands still run one at a time on the main thread, in arrival order

### 3.2 Requests and responses

```json
→ {"jsonrpc":"2.0","id":1,"method":"track.add","params":{"kind":"instrument","name":"Bass","instrument":"BassSynth"}}
← {"jsonrpc":"2.0","id":1,"result":{"trackID":"6F1C…","index":3}}
```

Errors carry a MyDAW reason code in the JSON-RPC `error`:

```json
← {"jsonrpc":"2.0","id":2,"error":{"code":-32001,"message":"Engine is running","data":{"reason":"ENGINE_RUNNING","hint":"Stop the transport first (transport.stop)."}}}
```

| reason | Meaning |
|---|---|
| `NO_PROJECT` | No project is open |
| `NOT_FOUND` | The given track, clip, plug-in, etc. does not exist |
| `INVALID_PARAMS` | Wrong parameter type or range (`data.field` names the field) |
| `ENGINE_RUNNING` | Only possible while stopped (instrument replacement, sample rate change, etc.) |
| `RECORDING` | Not possible while recording |
| `NEEDS_CONFIRMATION` | Destructive operation without `confirm: true` (§6.2) |
| `BUSY` | Export, project loading or a user drag is in progress |
| `DISABLED` | External control is off in settings |
| `INTERNAL` | Anything else (details in `message`) |

### 3.3 Long-running commands

Opening a project, loading an instrument (heavy ones take seconds) and export (real time) **wait until done** before responding by default (maximum wait `timeoutSec`, default 600 s). With `"async": true` they return `{"jobID": …}` at once, handled with `job.status` / `job.wait` / `job.cancel`.

### 3.4 When MyDAW is not running

When the AI **calls a tool** and mydaw-mcp cannot connect to the socket, it launches the MyDAW.app it lives in (or the bundle ID) with `open` and waits up to 30 s for the socket. AI clients start their MCP servers at every session, so MyDAW is never launched then (initialize, tool listing): MyDAW must not open for work unrelated to it (decided 2026-12-19). When MyDAW runs with external control off it returns `DISABLED` and tells the AI: "Turn on external control in MyDAW's settings."

### 3.5 Notifications (stage 2)

`events.subscribe` sends these as JSON-RPC notifications: transport state (play, stop, record), playhead position (at most 10 per second), project changes, export progress, errors. MCP does not use them for now (MCP tool calls are request/response, which is enough); mydawctl's `watch` and the tests use them.

## 4. Command layer

### 4.1 Naming

`domain.action` (lower case, `_` separated). Examples: `project.open`, `track.set_volume`, `midi.add_notes`. Domains match the headings in §5.

### 4.2 Addressing targets (references)

UUIDs are hard for an AI to keep, so every command accepts any of these:

| Form | Example | Notes |
|---|---|---|
| ID | `"track":"6F1C…"` | Exact. Returned by `project.get_state` |
| Index | `"track":3` | Order from the top of the arranger (1-based, folder rows not counted) |
| Name | `"track":"Bass"` | Exact match. If several share the name: `INVALID_PARAMS` (candidates in `data`), not `NOT_FOUND` |

Clips are `{"track":…, "clip":…}` (clip ID or index within the track); plug-ins are `{"track":…, "slot":1}` (insert position, 1-based) or `"plugin":"<ID>"`. MASTER and FX are `"track":"MASTER"` and `"fx":"A"` (name or index). `"clip":"selected"` targets what the user has selected on screen (§4.4-4).

### 4.3 Units

| Quantity | Unit | Notes |
|---|---|---|
| Position (general) | A `"bar:beat:tick"` string, beats (number) or seconds (`{"sec": 12.5}`) | Bars and beats are 1-based, ticks at 960 PPQ. Converted along the meter (`MusicalMeter`) |
| MIDI notes | Ticks (relative to the clip start) or `bar:beat:tick` | Pitch as a number (0–127) or `"C4"` (C4 = 60) |
| Volume | dB (`-inf` allowed) | Converted to the internal 0…`MixerGain.maximum` |
| Pan | -100 (L) to +100 (R) | Converted to the internal -1…1 |
| Length | Seconds, beats, or a note value such as `"1/16"`, `"1/8T"` | |

Returned positions give both beats and seconds; volumes are returned in dB.

### 4.4 Implementation policy

1. A command handler only calls existing `ProjectState` methods. Newly needed processing goes into `ProjectState` extensions (`ProjectState+Control*.swift`), written so the UI can use it too.
2. **Separate dialogs from processing.** Where a confirmation or choice dialog is bound up with the processing (`confirmDeleteTrack`, `chooseMIDIFileToImport`, `saveProjectAs`, `moveUnusedRecordings`, `optimizeRecordings`, `confirmQuit`, the export dialog, etc.), add a dialog-free version that takes parameters, and make the UI version call it (methods already split, like `deleteTrack` / `importMIDIFile(url)`, are used as they are).
3. **Piano roll operations**: `PianoRollController` is tied to the screen, so the note-editing operations that must work without opening it (quantize, length, velocity, transpose, swing, etc.) are extracted into pure functions that take and return note arrays, used by both the piano roll and the commands.
4. **Do not depend on the selection** (decided): many UI methods act on "the selected clips". Commands take their targets as parameters and call selection-free versions of the methods (adding them where missing). The user's on-screen selection is never changed. The selection can be read with `selection.get`, and `"clip":"selected"` targets what is selected.
5. **Undo**: mutating commands create the same undo records as the UI. A `batch` (§4.5) is one undo step as a whole. Operations the current Undo cannot reverse (deleting a track, etc.) stay irreversible and are treated as destructive (§6.2).
6. Everything runs on `@MainActor`. Waiting work is `async` and never blocks the main thread (so the click-latency improvements are not undone).

### 4.5 Common commands

| Command | Purpose |
|---|---|
| `system.ping` | Liveness. MyDAW version, protocol version, whether a project is open |
| `system.list_commands` | All commands with name, description, parameter definition and attributes |
| `system.describe` | Text on units, reference forms and caveats (the AI reads this first) |
| `batch` | Runs an array of commands in order. On failure, reverts the changes so far and stops (`atomic: true`, default). One undo step |
| `job.status` / `job.wait` / `job.cancel` | §3.3 |
| `events.subscribe` / `events.unsubscribe` | §3.5 (stage 2) |

## 5. Command list

Attributes: **M** mutating (undoable), **D** destructive (needs `confirm`), **S** stopped only, **L** long-running (§3.3).

### 5.1 Project (`project.*`)

| Command | Attr | Purpose |
|---|---|---|
| `project.get_state` | | Summary of the whole project (§7). `detail`: `summary` / `full`; `include`: tracks, clips, notes, etc. |
| `project.new` | D L | New project (location, name, BPM, meter, sample rate). `D` when the current project has unsaved changes |
| `project.open` | D L | Opens a `.mydaw`. `D` when there are unsaved changes |
| `project.save` / `project.save_as` | M | Save / Save As (path given) |
| `project.close` | D | Close |
| `project.list_recent` | | Recent projects |
| `project.get_tempo_map` | | Every tempo and time signature of the song |
| `project.set_tempo` / `project.set_meter` | M | BPM (optionally from `at`, `gradual`), meter (1–16 over 4 or 8, optionally from `bar`) |
| `project.delete_tempo` / `project.delete_meter` | M S | Remove a change |
| `project.set_song_range` | M | Song start and end flags |
| `project.set_punch_range` | M | Punch range and on/off; `repeat` turns repeat playback of the same range on/off (V6.1; not together with the punch) |
| `project.optimize_recordings` | D L | Optimize recordings (same as the menu) |
| `project.move_unused_recordings` | D | Move unused recordings to Unused |

### 5.2 Transport (`transport.*`)

| Command | Attr | Purpose |
|---|---|---|
| `transport.get` | | Playing, recording, playhead (beats, seconds, `bar:beat:tick`) |
| `transport.play` / `transport.stop` | | Play / stop. `play` takes `from` and `until` (stop at a position) |
| `transport.record` | D | Start recording (needs a record-armed track) |
| `transport.locate` | | Move the playhead (`to: "song_start"` for `rewindToSongStart`) |
| `transport.set_metronome` | M | On/off, volume, timing offset |
| `transport.set_record_options` | | Rollback (on / bars), MIDI record mode (overdub / replace), auto-scroll, snap |

### 5.3 Tracks, folders, buses (`track.*`, `folder.*`, `bus.*`)

| Command | Attr | Purpose |
|---|---|---|
| `track.list` | | Track list (ID, name, kind, folder, M/S, volume, pan, output) |
| `track.add` | M | Audio / instrument. Name, position, folder, instrument (as in §5.9), channel (mono / stereo), color |
| `track.delete` | D | Delete (currently not undoable) |
| `track.duplicate` / `track.move` | M | Duplicate, reorder (position, folder) |
| `track.set` | M | Name, color, height, channel mode, input channel, output in one call |
| `track.set_volume` / `track.set_pan` | M | Same as the mixer's group operations (`setMixerVolume`, etc.). `group: false` for the track alone |
| `track.set_mute` / `track.set_solo` | M | Takes a value (true / false), not a toggle |
| `track.set_record_arm` / `track.set_input_monitor` | | Record arm, input monitoring |
| `track.set_instrument` | M S L | Replace the instrument |
| `track.set_instrument_output` | M | Show and assign multi-out outputs |
| `folder.add` / `folder.delete` / `folder.duplicate` / `folder.move` / `folder.set` | M (delete is D) | Folders. `set` covers name, open/closed, M/S, group (§5.17) |
| `bus.add` / `bus.delete` | M (delete is D) | Buses |

### 5.4 FX channels, sends (`fx.*`, `send.*`)

| Command | Attr | Purpose |
|---|---|---|
| `fx.add` / `fx.delete` / `fx.rename` | M (delete is D) | FX channels |
| `fx.set` | M | Volume, pan, mute, solo, color |
| `send.set` | M | Track → FX send level (dB). 0 linear means -inf |

### 5.5 Audio clips (`clip.*`)

| Command | Attr | Purpose |
|---|---|---|
| `clip.list` | | Clips on a track (ID, position, length, gain, fades, mute, file). Clips edited in an ARA plug-in such as Melodyne have `editedWith` (V6.1; no command edits them) |
| `clip.import_audio` | M S L | Paste an audio file (`path`) onto an audio track (`track`) at a position (`at`, e.g. `"9:1:0"`). Copied into the project's Recordings, converted to a 24-bit WAV at the current rate when rate or bit depth differ (the original may be deleted afterwards). Meant for WAVs made outside MyDAW |
| `clip.move` | M | Move to a given position / track (several at once) |
| `clip.trim` | M | Set start and end |
| `clip.split` | M | Split at positions (several clips, several positions) |
| `clip.bring_to_top` | M | Puts a clip on the top layer of its track (numbers are layer order, so they change) |
| `clip.delete` / `clip.duplicate` / `clip.copy` / `clip.cut` / `clip.paste` | M | Same as the existing edits (paste takes position and track) |
| `clip.set` | M | Gain (dB), fade-in/out length and curve, mute |
| `clip.set_pitch` | M L | Changes the pitch at the same length (V6.1): `semitones` (−12 to 12 in steps of 0.01), `keep_formants`. Clips of a group change together |
| `clip.normalize` / `clip.reverse` / `clip.strip_silence` | M L | Existing processing (strip_silence takes threshold etc.) |
| `range.split` / `range.delete` / `range.crop` | M | Split, delete, crop over a time range (+ tracks) — today's time-selection operations |

### 5.6 MIDI clips (`midiclip.*`)

| Command | Attr | Purpose |
|---|---|---|
| `midiclip.list` | | Clip list (ID, position, length, mute, note count) |
| `midiclip.create` | M | Create an empty clip (track, position, length). `notes` can be passed along |
| `midiclip.move` / `midiclip.trim` / `midiclip.split` / `midiclip.merge` | M | Existing edits |
| `midiclip.delete` / `midiclip.duplicate` / `midiclip.copy` / `midiclip.paste` | M | |
| `midiclip.set_mute` | M | |
| `midiclip.import_smf` | M L | Import an SMF (whether to use its tempo) |
| `midiclip.export_smf` | | Write a clip as an SMF (new; so AI-made content can be used elsewhere; stage 6) |

### 5.7 Notes (`midi.*`)

| Command | Attr | Purpose |
|---|---|---|
| `midi.get_notes` | | Notes in a clip (filter by range and pitch) |
| `midi.add_notes` | M | Array of `{start, length, pitch, velocity, channel}`. Chord names are not expanded (the AI does that) |
| `midi.set_notes` | M | Replace all notes in a range (can empty it) |
| `midi.edit_notes` | M | Change position, length, pitch, velocity, mute of notes given by ID (index within the clip) |
| `midi.delete_notes` | M | By index, or by range and pitch |
| `midi.quantize` | M | Grid, strength, start/end, keep length (as in the piano roll) |
| `midi.transpose` | M | In semitones |
| `midi.set_length` | M | Fixed length, legato, remove overlaps |
| `midi.set_velocity` | M | Fixed, scale, offset |
| `midi.swing` | M | Swing |
| `midi.get_events` / `midi.set_events` | M | CC, pitch bend, aftertouch, program change |
| `midi.drum_map` | | Drum map (note numbers and names, e.g. for a drum instrument) |

The target is `{track, clip}`. Without `clip`, the clip containing `at` (a position) is used; `createClip: true` chooses to run `midiclip.create` automatically when there is none.

### 5.8 Mixer, MASTER (`mixer.*`, `master.*`)

| Command | Attr | Purpose |
|---|---|---|
| `mixer.get` | | Volume, pan, M/S, sends and inserts of every channel |
| `mixer.get_levels` | | Current meter values (track, FX, MASTER peaks in dB) |
| `master.set_volume` | M | MASTER volume |

### 5.9 Plug-ins (`plugin.*`)

| Command | Attr | Purpose |
|---|---|---|
| `plugin.list_available` | | Available effects / instruments (name, manufacturer, type, AU / VST3, built-in or not) |
| `plugin.insert` | M L | Insert into a track, FX or MASTER slot. Given by name (`"MyChannelStrip"`) or `{type, subType, manufacturer}` |
| `plugin.remove` / `plugin.move` | M | Remove, reorder |
| `plugin.set_enabled` | M | On/off (through the current `PluginSwitchAudioUnit` mechanism) |
| `plugin.list_params` | | Parameters (address, name, unit, range, current value, value names) |
| `plugin.get_param` / `plugin.set_param` | M | Read and set values (in real units; `normalized: true` for 0–1) |
| `plugin.list_presets` / `plugin.load_preset` | M | AU factory / user presets |
| `plugin.get_state` / `plugin.set_state` | M | State (same format as the project file, base64) |
| `plugin.open_ui` / `plugin.close_ui` | | Open / close the GUI |

- AU parameters are read and written through `AUParameterTree`. The built-in MyPlugIn effects are AUs, so this covers all of them.
- For VST3, the first stage checks whether `VST3AudioUnit` exposes parameters on the AU side (if not, reading and writing through `VST3NativeInstance` is added; §10).
- Parameter changes are not undoable, as when the user moves them in the GUI (same as today). Instead, `system.describe` explains that saving with `plugin.get_state` lets you restore them.

### 5.10 Volume automation (`automation.*`)

| Command | Attr | Purpose |
|---|---|---|
| `automation.get` | | Points and on/off for a track / MASTER |
| `automation.set_enabled` | M | [A] on/off |
| `automation.set_points` | M | Replace all points with an array (position, dB, curve: bend up to the next point, -1 … 1, 0 straight, positive bulges upwards) |
| `automation.add_point` / `automation.move_point` / `automation.delete_point` | M | |

### 5.11 Recording, I/O (`record.*`, `audio.*`)

| Command | Attr | Purpose |
|---|---|---|
| `audio.get_devices` | | Input/output devices, current settings, sample rate, buffer size |
| `audio.set_devices` | S D | Devices, sample rate, buffer size (restart when needed, confirmed on the AI side) |
| `audio.set_recording_compensation` | M | Manual recording compensation (ms) |
| `record.set_input` | M | A track's input channel (`setInputRouting`) |

Recording itself uses `track.set_record_arm` and `transport.record`. So that an AI never starts recording on its own, `transport.record` requires `confirm` (§6.2).

### 5.12 Export, import (`export.*`, `import.*`)

| Command | Attr | Purpose |
|---|---|---|
| `export.mix` | L | Master export. Format (WAV / MP3), bit depth, sample rate, range (song range / given), folder and file name. Overwriting is `D` |
| `import.audio` | M L | Same as `clip.import_audio` |
| `import.midi` | M L | Same as `midiclip.import_smf` (creating new tracks) |

Export runs offline by default since 2026-12-26; `real_time: true` renders it as it plays. While one of MyDAW's own instruments is still loading its sounds, `export.status` reports the stage `loading_instruments` and the export starts afterwards.

### 5.13 View (`view.*`)

| Command | Purpose |
|---|---|
| `view.zoom` | Horizontal (pixels per second), vertical (track height), fit to a range |
| `view.show_panel` | Bottom panel (mixer / piano roll) |
| `view.open_piano_roll` | Open a clip in the piano roll |
| `view.scroll_to` | Scroll to a position / track |
| `view.show_tuner` | Show the tuner |
| `view.screenshot` | Image of the main window (PNG path), so the AI can check the screen (stage 6) |

### 5.14 Analysis (`analyze.*`, stage 6)

The AI cannot hear, so these return numbers:

| Command | Purpose |
|---|---|
| `analyze.file` | Peak, true peak, RMS, loudness (LUFS, max short-term), length of an audio file |
| `analyze.mix` | `export.mix` to a temporary file, then `analyze.file` (takes real time) |
| `analyze.clip` | Peak, RMS and silent sections of a clip's range |

### 5.15 Undo, selection, app (`edit.*`, `selection.*`, `app.*`)

| Command | Attr | Purpose |
|---|---|---|
| `edit.undo` / `edit.redo` | | |
| `edit.can_undo` | | Whether undo and redo are available |
| `selection.get` | | Tracks, clips, notes and time range selected on screen (read only; no command changes it) |
| `app.check_for_updates` | | Check for updates |
| `app.quit` | D | Quit (whether to save unsaved changes is a parameter) |

### 5.16 Takes (`take.*`, V5.2)

A take is given by `track` and `take` (its number, 1 for TAKE 01). Takes are not counted in track numbers.

| Command | Attr | Purpose |
|---|---|---|
| `take.list` | | Numbers, R, S and clips of the takes |
| `take.enable` | M S D | Turn take mode on (cannot be turned off; clears the undo history) |
| `take.add` | M S | Add an empty take |
| `take.delete` | M S D | Delete a take with its clips |
| `take.set_record_arm` | | R of a take |
| `take.set_solo` | M | S of a take |
| `take.copy_to_track` | M L | Copy a range (`start`, `end`) to the track (one undo step) |

`clip.*` works on clips in takes by ID, or by `track` + `take` + number. `clip.move` / `clip.duplicate` accept `to_take`, and `clip.import_audio` / `range.*` accept `take`. Clip info carries `take` (the take it is in) and `sourceTake` (the take it was copied from), and the range in `selection.get` carries its take number.

### 5.17 Group folders (V5.4)

- `group` of `folder.set` turns it on or off. When tracks in it have takes: `INVALID_PARAMS` with their names. When clips are not aligned: `NEEDS_CONFIRMATION`; with `confirm: true` they are filled with silence.
- `without_takes: true` of `track.duplicate` / `folder.duplicate` leaves out the takes.
- `clip.*` (except `import_audio`), `range.*`, `take.*`, `track.set_record_arm` and `track.set_input_monitor` on one track apply to every audio track of the group. The others changed are listed under `group` in the result (`tracks` for `range.*`). Send a command for one track only; repeating it for the others applies it again.
- Clips of a group cannot be moved or copied to another track. `to_take` of `clip.duplicate` puts them in that take of each track.
- What cannot be taken back (turning off or deleting a group folder with takes, moving tracks in or out of one) answers `NEEDS_CONFIRMATION`; otherwise `confirm` is not needed.
- In the state JSON folders carry `group`, and audio tracks in a group `group: true`.

## 6. Safety and usability

### 6.1 Turning it on

- The socket is opened only when "External control (AI)" is on in settings (a section on the audio settings screen). **Off by default.**
- While on, a small indicator (e.g. an "AI" lamp) shows in the transport bar and lights while external commands arrive. Clicking it shows the recent command log.
- The log is `~/Library/Logs/MyDAW/Control.log` (time, command, result; old entries dropped past 1 MB, as with `MeterRecovery.log`).

### 6.2 Destructive operations

- Commands with attribute **D** do not run without `confirm: true` and return `NEEDS_CONFIRMATION`. `data` says what would be lost, so the AI confirms with the user and calls again with the flag (the MCP tool descriptions say so too).
- **MyDAW shows no dialogs** (decided 2026-12-19). While an external command runs, no modal dialog or sheet is shown — no confirmations, choices or completion notices — so MyDAW's screen never stalls an AI-driven session. Everything that needs confirming is returned to the AI as `NEEDS_CONFIRMATION` and confirmed with the user on the AI side. Dialogs that today's processing shows along the way (audio-settings restart confirmation, export completion, recordings-maintenance results, etc.) are not shown when called from an external command; their content goes into the response's `result`.
- Commands that write files (save, export, save as) may write only under the project folder, `~/Documents/MyDAW`, `~/Music` and `~/Desktop`. Elsewhere needs `confirm`.

### 6.3 Interaction with the user's own operations

- External commands run one at a time on the same main thread as the user's operations, so state cannot be corrupted. While the user is dragging (`clipDragPreview`, marquee, a fader, a note in the piano roll), mutating commands are refused with `BUSY`.
- External changes go into the Undo history too (they can be undone from the Undo menu).

## 7. Returning state (`project.get_state`)

So that the AI can grasp the whole with few tokens, the default is a summary:

```json
{
  "project": {"name":"Song1","path":"~/Music/Song1/Song1.mydaw","bpm":120,"meter":"4/4","sampleRate":48000,
              "songRange":{"start":"1:1:0","end":"33:1:0"},"dirty":true},
  "transport": {"playing":false,"recording":false,"position":{"bbt":"1:1:0","beat":0,"sec":0}},
  "tracks": [
    {"index":1,"id":"6F1C…","name":"Drums","kind":"instrument","instrument":"DrumKit","folder":null,
     "volumeDB":0.0,"pan":0,"mute":false,"solo":false,"output":"Master",
     "inserts":["MyChannelStrip"],"sends":{"A":-12.0},"clips":4,"range":{"start":"1:1:0","end":"33:1:0"}}
  ],
  "fx": [{"index":1,"name":"A","inserts":["MyReverb"],"volumeDB":0.0}],
  "master": {"volumeDB":0.0,"inserts":["MyMaximizer"]}
}
```

`detail: "full"` adds clip and plug-in details; notes are fetched separately with `midi.get_notes` (there can be many).

## 8. Where the code goes

| Location | Contents |
|---|---|
| `Sources/Control/ControlServer.swift` | Socket listener (`socket` / `bind` / `listen`, accepted on a dispatch queue, run on the main actor), newline-delimited reading and writing |
| `Sources/Control/ControlProtocol.swift` | JSON-RPC types, error reason codes |
| `Sources/Control/CommandRegistry.swift` | Registration, lookup, parameter validation, attribute checks (D / S / BUSY), undo grouping |
| `Sources/Control/ControlReferences.swift` | Reference (ID / index / name) and unit (`bar:beat:tick`, dB, note names) conversion |
| `Sources/Control/StateSerializer.swift` | Building the state in §7 |
| `Sources/Control/Commands/*.swift` | Commands per domain (`ProjectCommands.swift`, `TrackCommands.swift`, `MIDICommands.swift` …) |
| `Sources/Control/ControlLog.swift` | The log in §6.1 |
| `Sources/Models/ProjectState+Control*.swift` | Processing separated from dialogs, selection-free versions (§4.4) |
| `Sources/Models/MIDINoteOperations.swift` | Note-editing pure functions extracted from the piano roll |
| `Tools/mydaw-mcp/main.swift` etc. | The relay (MCP and CLI). Foundation only, no external libraries |

- `scripts/build.sh` compiles all of `Sources/*` into one binary, so the relay lives outside `Sources` (`Tools/`), is built separately with `swiftc` and copied to `MyDAW.app/Contents/Helpers/mydaw-mcp`. It is signed in the same step.
- New sources are also added to `MyDAW.xcodeproj` (`project.pbxproj`).
- The relay ships in the public release's MyDAW.app (§10).
- Registering with AI clients is described in the manual: Claude Code (`claude mcp add mydaw -- /Applications/MyDAW.app/Contents/Helpers/mydaw-mcp`) and Claude Desktop (a sample config file). The settings screen gets a "Copy registration command" button.

### 8.1 How the MCP tools are presented

There will be around 150 commands; exposing each as an MCP tool would crowd the AI's context. Two tiers instead:

Decided by the command attribute `core` (set in MyDAW; the relay only reads it from `system.list_commands`). Tool names are command names with `.` replaced by `_` (`transport.play` → `transport_play`). While MyDAW is not running the tool list has only the generic tools; once the first call reaches MyDAW, `notifications/tools/list_changed` announces the individual ones.

1. **Frequent ones as individual tools** (about 15): `get_state`, `transport` (play / stop / locate), `add_track`, `set_mixer`, `add_notes`, `get_notes`, `insert_plugin`, `set_plugin_param`, `export_mix`, `undo`, etc.
2. **The rest through generic tools**: `mydaw_describe`, `mydaw_list_commands` (filter by domain), `mydaw_run_command(command, params)`. `batch` comes in stage 3 as a command, called through `mydaw_run_command`.

Which ones become individual tools is decided by trial (reviewed in stage 7).

## 9. Windows version

Ported once the Mac spec (command names, parameters, responses) is settled. Transport becomes a named pipe (`\\.\pipe\MyDAW-control`); the relay (mydaw-mcp.exe) and command definitions stay the same. The command definitions are saved as JSON (the output of `system.list_commands`), and a test checks that both versions match.

## 10. Decisions and open checks

Decided (2026-12-19):

- **Included in the public release.** Part of the public GitHub release (MIT). Off by default (§6.1). The `mydaw-mcp` relay ships inside the release's MyDAW.app.
- **All confirmation on the AI side.** MyDAW shows no dialogs (§6.2).
- **The selection is never changed.** External operations name their targets directly and leave the user's on-screen selection alone (§4.4-4). The AI can read the selection (`selection.get`, `"clip":"selected"`) but not change it.
- **External changes to the clip open in the piano roll**: shown in the open piano roll at once (it is not closed). Only while the user is dragging in the piano roll are mutating commands refused with `BUSY` (the AI waits and retries). External changes go into the Undo history.

To check:

- **VST3 parameters** (checked 2026-12-19): `VST3AudioUnit` has no `parameterTree`, and the C++ bridge (`VST3Host/VST3HostBridge`) has no parameter functions. Stage 4 adds IEditController listing / get / set to the bridge and passes the values to processing (IParameterChanges).

## 11. Stages

| Stage | Contents | Verification | Estimate |
|---|---|---|---|
| 1. Foundation | ControlServer, CommandRegistry, reference and unit conversion, `system.*`, `project.get_state`, `transport.*`, settings on/off and indicator, log, mydawctl. VST3 parameter check | Play, stop and read state with mydawctl. `DISABLED` when off | 2–3 days |
| 2. Relay (MCP) | mydaw-mcp, auto-launch, two-tier tools, build and bundling | Register in Claude Code, read state, play and stop | 1–2 days |
| 3. Editing | Tracks, folders, buses, FX, sends, mixer, clips, MIDI clips, notes, `batch` and undo, dialog separation | Have the AI make a 4-bar song and undo all of it | 4–5 days |
| 4. Plug-ins, automation | Insert, remove, parameters, presets, state, volume automation, instrument replacement | Read and write values on built-in effects and third-party AU / VST3 | 3 days |
| 5. Recording, export, settings | Recording, export, import, audio settings, recordings maintenance, destructive-operation confirmation | End to end from the AI through export | 2 days |
| 6. Analysis, notifications, view | `analyze.*`, `events.*`, `view.*` (including screenshots), SMF export | The AI reports the LUFS of an exported song | 2–3 days |
| 7. Finish | Manual (jp/en), source spec and analysis docs, release notes, review of tool presentation | | 1–2 days |

### Progress

- 2026-12-19: stage 1 implemented (build 4.1.20261219.1332, awaiting the user's check). `Sources/Control/` (socket server, command registry, references and units, state, log, AI lamp, settings section), `Tools/mydaw-mcp` (CLI mode), and `scripts/build.sh` builds `Contents/Helpers/mydaw-mcp`. Commands: `system.ping` / `system.list_commands` / `system.describe` / `project.get_state` / `transport.get` / `transport.play` (from, until) / `transport.stop` / `transport.locate`. The socket layer was tested on its own (lines arriving together or split, broken JSON, a 5 MB line, concurrent connections, mode 0600, removal at stop). `project.get_state` has no "unsaved changes" field yet: MyDAW does not track unsaved changes; added in stage 3.

- 2026-12-19: stage 1 confirmed by the user. Stage 2 implemented: `Tools/mydaw-mcp/MCPServer.swift` (MCP server without arguments: initialize, tools/list, tools/call, ping; MyDAW launched only on a tool call; reconnects to a restarted MyDAW), the `core` command attribute, and the settings button "Copy Command for Claude Code" (`claude mcp add --scope user mydaw -- <Helpers/mydaw-mcp>`). The MCP exchange was checked against the running MyDAW (stage 1 build) with read-only commands.

- 2026-12-19: stage 2 confirmed by the user (build 4.1.20261219.1407; registered in Claude Code at user scope, driven from a new conversation). The copied registration command finds `claude` and uses its full path (with Claude Code only in VS Code there is no `claude` in the shell).
- 2026-12-19: stage 3 part (1), tracks / folders / buses / FX / sends / mixer, implemented (`Sources/Control/Commands/TrackCommands.swift`; dialog-free, selection-free versions in `ProjectState+Control.swift`). Commands: track.list / add / delete(D) / duplicate(S) / move / set (name, color, mono/stereo, input, output) / set_volume / set_pan / set_mute / set_solo / set_record_arm / set_input_monitor / set_instrument(S); folder.add / delete / duplicate(S) / move / set; bus.add(S) / delete(D,S); fx.add / delete(D) / set; send.set; mixer.get / get_levels; master.set_volume. Faders go up to +6 dB.
- 2026-12-19: stage 3 part (2), audio clips, implemented (`ClipCommands.swift`): clip.list / import_audio (S, L) / move (position, other track) / trim (start, end) / split (several positions) / delete (file kept) / duplicate (position, other track) / set (gain, fade lengths and curves, mute) / normalize / reverse; range.split / delete / crop (time range + tracks); edit.undo / redo / can_undo. Each clip edit is one Undo step, as in the UI; mute is not an Undo step, also as in the UI. Clips are named by ID or by track + number (layer order). Not while recording; editing while playing is allowed as in the UI (import only while stopped). Normalize and reverse share the UI code, split out into per-clip functions. clip.copy / cut / paste are not made: clip.duplicate with position and track covers them. strip_silence is deferred together with its parameter design.
- 2026-12-19: stage 3 parts (3) and (4) implemented, which completes stage 3. (3) `MIDICommands.swift`: midiclip.list / create (with notes) / move / trim / split(S) / delete / duplicate / set_mute / import_smf (S; by default all the file's parts into one clip, `file_track` for one part, `at` for the position, tempo and meter only with `use_tempo` / `use_meter`; no dialogs); midi.get_notes / add_notes (with `track` alone: the clip there, else a new whole-bar clip) / set_notes / edit_notes / delete_notes / transpose / quantize (grid, strength, start/end, keep length) / set_velocity (fixed, scale, offset) / set_length (fixed, remove overlaps) / drum_map. Note positions are timeline positions; pitches are numbers or names (C3 = 60, as MyDAW's piano roll); lengths are beats, note values ("1/8", "1/16t", "1/4.") or ticks. Note edits widen the clip to whole bars (as the piano roll). An open piano roll shows the change at once; when the note count changes its note selection is cleared. (4) `batch` (ControlCommands.swift): runs commands in order with their clip / MIDI / automation edits as one Undo step (endClipEdit stays open while `ProjectState.clipEditHoldDepth` > 0); with `atomic` (default true) a failure undoes the edits so far (track and mixer changes stay). Also project.save (stopped, only a project with a file; errors come back in the response, not as a dialog: `saveProject(onError:)`) and selection.get (reads the on-screen selection). No unsaved-changes tracking (MyDAW always asks about saving at quit). Deferred: midi.swing, midi.get_events / set_events, clip.strip_silence.
- 2026-12-19: stages 4-6 implemented (build 4.1.20261219.1726). Tempo etc. (`SettingsCommands.swift`): project.set_tempo (20-400; MIDI stays on its bars, audio keeps its seconds, as in the UI) / set_meter / set_song_range / set_punch_range, transport.set_metronome / set_record_options. Stage 4 (`PluginCommands.swift`): plugin.list_available / list / insert(S) / remove(D,S) / move(S) / set_enabled / open_ui / close_ui / list_params / get_param / set_param (several at once; AU values in units, VST3 0-1, choices by text) / list_presets / load_preset (AU only) / get_state / set_state (base64). Instruments: `track` + `instrument: true`. VST3 parameters: the C++ bridge gained MyDAWVST3GetParameterCount / GetParameterInfo / GetParamNormalized / SetParamNormalized / ParamToString (a set goes through IEditController::setParamNormalized and, like a GUI edit, componentHandler.performEdit to the processor). Automation (`AutomationCommands.swift`): automation.get / set_enabled / set_points (replace a range) / add_points / delete_points (the design's add_point / move_point / delete_point became list forms). Stage 5 (`ExportCommands.swift`): export.mix (real time, in the background, returns at once; export.status, export.cancel; overwrite: true to replace), transport.record (D), audio.get_devices (changes stay in MyDAW's settings). During an export, changing commands and the transport answer BUSY. Stage 6 (`AnalyzeViewCommands.swift`, `AudioAnalysis.swift`): analyze.file / analyze.clip (sample peak, RMS, integrated LUFS with BS.1770-4 gating, short-term max, loudness range, silences; checked with a 1 kHz sine), view.open_piano_roll / show_panel / zoom / screenshot (own window to PNG), midiclip.export_smf (format 0 with tempo and meter; read back with MyDAW's reader). Not made: project.new / open / close / save_as (tied to dialogs and the sample-rate relaunch), audio.set_devices, events.*, analyze.mix (export.mix then analyze.file does it), true peak.
- 2026-12-21: so the AI picks presets quickly, plugin.list_presets now adds "guide" (a list of what each preset sounds like), read from `~/Documents/MyDAW/AIGuides/<plug-in name without "Vendor: ">.md`, which the plug-in installs (MyDAW ships none). mydaw_describe now says: list_presets → load_preset; pick from the guide, never search files or other projects. Cause: the built-in chat, asked for a Brass sound, dug through bank backups and another project's state data after an empty preset list. Build 4.2.20261221.1152.
- 2026-12-21: guides also for the sample player (sets and variations exposed as presets) and the drum kit (no presets; the guide gives its note map). mydaw_describe now says: before writing notes for an instrument not used yet (drums especially), call plugin.list_presets; its guide may give the note map and playable range. Build 4.2.20261221.1203.

## 12. Tests

- **Round trip per command**: mydawctl scripts do change → `project.get_state` → compare with expected → `edit.undo` → compare with the original.
- **Save round trip**: save a project built by external commands, reopen it, check the state matches.
- **Concurrent operation**: change mixer and notes repeatedly during playback; audio must not drop out and no engine exceptions (pending connects, etc.) may occur.
- **Bad input**: nonexistent references, out-of-range values, broken JSON and dropped connections must not crash the app.
