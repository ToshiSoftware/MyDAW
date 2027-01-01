# ARA support (Melodyne and others): development plan

Written: 2027-01-01. Target version: V6.1 (V6.2 when planned). Status: approved (2027-01-01), all stages done, 1 to 3 confirmed

Opens a chosen audio clip in Melodyne to correct its pitch note by note. Melodyne's editor is shown in a window of its own, as for effect plug-ins. The recordings are not changed.

The mechanism is not tied to Melodyne: it serves ARA plug-ins that process the sound of a clip and give it back. At first only Melodyne is tested and officially supported. "Plug-in" below means an ARA plug-in.

★ marks what this design adds to what was asked for.

## 1. Specification

### 1.1 Use

1. Right-click an audio clip and choose Edit with ARA ▸ Melodyne.
2. Melodyne's window opens and shows the notes once the analysis is done.
3. Move notes in Melodyne. The clip takes over the result after each action; there is no Apply.
4. Close the window. The edits are saved in the project and can be continued later.

| Item | Description |
|---|---|
| Applies to | One audio clip, also in a take. Not MIDI clips |
| Shown in the window | The clips of the same track that use the same plug-in, with the opened clip selected. Bar numbers match the song |
| ★ Window | Only one. Opening another clip switches what it shows |
| ★ One per clip | A clip can use one plug-in. Its edits must be removed before another is used |
| ★ Playback | MyDAW can play, stop and locate while the window is open, and follows such requests from Melodyne |
| ★ Preview | Holding a note while stopped sounds it, through the track's effects |
| ★ Undo | One action in Melodyne is one undo step in MyDAW |
| ★ Going back | Edit with ARA ▸ Remove Edits returns to the recording. It can be undone |
| ★ Mark | Clips changed by a plug-in show "ARA", where the pitch change is shown |
| ★ Recording | The window cannot be opened while recording, and closes when recording starts |

- The menu lists the tested plug-ins that are installed on this Mac. With none, and no edits in the clip, Edit with ARA is not shown.

### 1.2 With other edits

| Edit | What happens |
|---|---|
| Split, duplicate, copy and paste | The edits are carried over. Later edits are separate for each clip |
| Drawing out a clip's edge | Up to 5 seconds on each side at once; beyond that the copy is made again (as with Change Pitch) |
| Change Pitch, following the tempo | Can be used together. They are applied to the plug-in's result |
| Reverse and others that write the sound to a new recording | The edits become part of the sound; the new clip has no plug-in state |
| Clips recorded together in a group folder | Only the chosen clip changes. The phase of the waveform changes, so this does not suit several microphones on one source |

### 1.3 On a Mac without the plug-in

- The corrected sound is there as a file, so the project plays and exports as it is. It cannot be edited further.
- If that file is gone too, the recording is played and a warning is shown. The edits stay in the project and come back on a Mac with the plug-in.

### 1.4 What Melodyne Essential can do

- Basic pitch correction (moving notes, double-clicking them onto the right pitch) was confirmed with the Essential edition on this Mac.
- Tools for the vibrato or drift within a note belong to the higher editions.

## 2. Findings

Measured with a small test host outside MyDAW, giving a synthetic sound (4 notes, 48 kHz mono, 12 seconds) to Melodyne 5.4.2 (AU, Essential). Not yet tried in MyDAW itself.

| Checked | Result |
|---|---|
| ARA | Versions 2.0 to 2.3, loaded in the same process in about 0.6 s |
| Analysis | 0.2 s for 12 seconds, 3.2 s for 5 minutes |
| Unedited sound | Identical to the recording |
| Correcting by double-click | −35.2 → −0.1 cents; the pitch of other notes stays |
| Dragging up 2 semitones | +40.0 → +239.9 cents |
| Notification of a change | None during a drag, one when the button is released |
| Rendering | 12 seconds in about 0.01 s, 5 minutes (unedited) in 0.3 s; also off the main thread, without latency |
| Waveform after an edit | The phase changes outside the edited note as well. A render started in the middle does not match the phase of one from the start |
| Putting a state back | One clip alone can be undone and redone with the window open |
| Two clips of one recording | Edited separately; edits can be cloned |
| Rendering more than is shown | Possible, without showing that range in the window |
| Preview while stopped | Sounds while a note is held |
| Size of the analysis | About 0.1 MB for 12 seconds, 2.1 MB for 5 minutes |
| Size of one clip's edits | 13 KB for a 12-second recording, 103 KB for 5 minutes (unedited) |
| Restoring edits without the analysis | Works after analysing again; fails before that |

- ARA SDK 2.3.0 is Apache 2.0 and can be included in MyDAW (MIT). Only its headers are needed.

Other ARA plug-ins on this Mac (AU; looked up, not run):

| Plug-in | Treatment |
|---|---|
| Synthesizer V Studio 2 ARA Plugin 2.0.4 | Singing synthesis. It makes a voice rather than processing a recording, so it is outside this design |
| VOCALOID Bridge AU 6.5.0 | The same |

The VST3 versions of Waves (WaveShell) and Ozone 11 also mention ARA; which of their functions support it was not looked into.

Not yet checked: real vocals, stereo recordings, showing clips stretched to the tempo, the preview during playback, and how undo in Melodyne's own Edit menu relates to MyDAW's.

## 3. Design

### 3.1 Method: write the corrected sound to a file and play that

| | A. Write and play a file (chosen) | B. Play straight from the plug-in |
|---|---|---|
| Playback engine | Unchanged; the same way as following the tempo and Change Pitch | Rebuilt so that the plug-in runs in the tracks' read-ahead |
| From an edit to hearing it | A moment for short clips (rendering itself takes about 0.01 s for 12 seconds) | With the next sound played |
| Mac without the plug-in | Plays | Does not play |
| Waveform | Drawn from the corrected sound | Has to be made separately |
| Disk space | One file per edit, about 4 MB for a 10-second clip (with 5 seconds on each side, 48 kHz mono) | None |

- By these measurements A responds almost as quickly as B.
- Because the phase changes, the clip's whole range is written again each time rather than only the changed notes.

### 3.2 Steps

1. Give the whole recording to the plug-in (analysed once per recording).
2. When a change is reported, take out that clip's edit data.
3. Render the clip's range ± 5 seconds off the main thread into a 32-bit float WAV in `Recordings/ARA`.
4. With a pitch change or stretching, run the present conversion (`ClipStretcher`) on that file.
5. Switch the file the clip plays. Steps 2 to 5 are one undo step.

- When no edits are left and the sound is that of the recording (the plug-in can be asked), the clip plays the recording again.

### 3.3 The ARA model

| ARA | MyDAW |
|---|---|
| Document | The open project; one per plug-in, made when first needed |
| Musical context | `TempoMap` (tempos and meters); changes are reported |
| Region sequence | A track with clips that use the plug-in |
| Audio source | One recording file, shared by clips |
| Audio modification | One per clip |
| Playback region (shown) | The clip's place and length |
| Playback region (rendered) | The clip ± 5 seconds, in a region sequence of its own that is not shown |

- There are two kinds of plug-in instances by role: one renders when a clip is converted, one provides the editor and preview while the window is open.
- All ARA calls are made on the main thread. Recordings are also read from other threads, so each reader has its own `AVAudioFile`.
- While the window is open a timer keeps asking for reported changes.
- For a clip stretched to the tempo, the shown region is stretched to match the song if the plug-in supports it, otherwise shown at the recording's length. The rendered region is never stretched.

### 3.4 Data

- `ara: ClipARAEdit?` is added to the present `ClipTempo`, next to `pitch`, so that splitting, duplicating, pasting, undo and adopting takes carry it along.
- `ClipARAEdit` holds the plug-in's ID and the ID of the edit data (a hash of its content). The plug-in's ID is a fixed name from MyDAW's list (`celemony.melodyne` for Melodyne). The ARA factory ID cannot be used, because Melodyne's changes with each version. Being fixed, the name also serves the Windows version. `ClipTempo.Rendered` also records it, and the copy is made again when it differs.
- `refreshStretchedClips` also makes a copy when there are ARA edits. The 5 spare seconds and making the copy again when an edge is drawn out work as for Change Pitch.

| Stored | Where | When lost |
|---|---|---|
| A clip's edit data | In the `.mydaw` file, compressed, the same content once | Cannot be brought back, hence not in a separate file |
| Analysis of a recording | `Recordings/ARA` (per plug-in and recording) | Analysed again before the edits are restored. They can be off if the note detection had been corrected by hand |
| Corrected sound | `Recordings/ARA` | Made again by the plug-in |

- Only with ARA edits is the format version 11. Otherwise it stays as it is, and older versions open the file without a warning.
- Deleting unused files and optimizing recordings look at other projects that share the Recordings folder, as now. Recordings of clips with ARA edits are not trimmed.
- The edit data carries the plug-in's archive ID. If the installed plug-in cannot read it, the corrected sound is played and the data is kept.

### 3.5 Window and preview

- Set up like the plug-in windows (in front of MyDAW, passing on the space bar and others). ⌘Z is MyDAW's undo; the restored state is given to the plug-in.
- The preview enters before the track's effects. It is not exported.

### 3.6 Differences between plug-ins

- ARA Audio Units are found by their "ARA" tag. Only those in a list of tested ones (`ARAPluginCatalog`) appear in the menu; at first that is Melodyne alone.
- To be added to the list, a plug-in must leave unedited sound unchanged, report changes, save and restore the edits of one clip, and render the edited sound to a file.
- These differences are not decided by name but by asking the plug-in:

| Asked | Used for |
|---|---|
| ARA version | Only 2.0 and later is used |
| Stretching | Whether the shown region is stretched (3.3) |
| Content it can analyse | Whether to ask for the analysis and wait for it |
| Latency | Aligning the start of the rendered sound |

- Head and tail time are not asked for: the 5 spare seconds on each side cover them.
- The Mac version uses AU only. ARA plug-ins that exist only as VST3 are left out for now.

### 3.7 Files

| File | Content |
|---|---|
| `VST3Host/ara/` | Headers and license of ARA SDK 2.3.0 |
| `VST3Host/ARAHost.mm`, `.h` | Talking to ARA; C functions for Swift |
| `Sources/Audio/ARAPluginCatalog.swift` | Finding the supported plug-ins |
| `Sources/Audio/ARAClipHost.swift` | Document, rendering |
| `Sources/Audio/ARAClipEditor.swift` | The window; passes edits and changes of the song between both sides; transport |
| `Sources/Audio/ARAWatchdog.swift` | Watching for hangs, restarting with ARA off |
| `Sources/Models/ClipARAEditing.swift` | Taking over edits, undo, turning ARA off |
| Changed | `ClipTempo`, `ProjectState+FollowTempo`, `ClipStretching`, `ProjectDocument`, `WaveformLaneView`, `AudioEngineManager`, `THIRD_PARTY_NOTICES.md` |

### 3.8 Pitfalls found with the test host

- With incomplete host callbacks the plug-in rendered silence without an error. It worked with a non-null host pointer, both the old and new transport callbacks, and the global sample rate set (fixed together, so which one mattered is not known).
- While rendering, the host must answer "playing" and give the position in samples.
- The first time its editor opens, Melodyne shows an information panel in it. It can be turned off in Melodyne.

### 3.9 Plug-in failures and licenses

| What happens | What MyDAW does |
|---|---|
| The plug-in throws an exception during a call | Catches it, takes the edit back and does not use the plug-in until restarted |
| It hangs while rendering | Gives up 3 seconds after Cancel, or after 60 seconds without progress, and does not use it until restarted. The stuck thread and its memory are not freed |
| Its analysis does not get on | Gives up after 60 seconds |
| Its license cannot be used | Asks with `isLicensedForCapabilities` before any edit and does not use it. Plays the corrected sound if there is one, otherwise the recording, and keeps the edit data. Once the license is back, opening the project restores the edit |

- Without a license Melodyne reports no error and renders edited parts wrongly (seen in a test), so it must always be asked first.
- Not prevented: a call on the main thread that never returns (opening the plug-in, restoring), an exception on a thread of the plug-in's own, and a crash from corrupted memory. After a forced quit, autosave brings the project back.
- Added in stage 2 (approved 2027-01-01): when the main thread does not come back for 10 seconds while the plug-in is at work or its window is open, another thread offers to wait or to restart with ARA off. The question goes away when the main thread is back. There is also a setting to turn ARA on and off.

## 4. Points to note

| Point | Description |
|---|---|
| Analysing long recordings | About 3 seconds for 5 minutes. MyDAW stays usable meanwhile |
| Size of the project file | Grows when a long recording is cut into many clips that are each edited (50 clips of a 5-minute recording: about 5 MB before compression) |
| Disk space | Each edit adds a file with the corrected sound. Unused ones are deleted when the project is next opened |
| Sound made again | The same pitch, but a slightly different phase |
| Crash of a plug-in | Ends MyDAW too, as with other AUs. Autosave brings the project back |

## 5. Stages

The state is committed before each stage.

| Stage | Content | To check |
|---|---|---|
| 1 | Talking to ARA, rendering, data and saving | Unedited sound identical, stereo, 44.1 and 48 kHz, saving and restoring, missing analysis or copies, missing plug-in, keeping the edit data of an unknown plug-in when saving again |
| 2 | Menu, window, taking over edits, undo, preview, transport, mark, watching for hangs, setting to turn ARA on and off | Correcting real vocals, editing during playback, ⌘Z and Melodyne's own undo, starting to record, changing projects and quitting |
| 3 | With other edits | Split, duplicate, paste, takes, drawing out edges, reverse, Change Pitch, songs with tempo changes, optimizing recordings, export |
| 4 | Texts in both languages, manual, release notes, analysis and specification documents | That they match the app |

- After stage 2 the main purpose, correcting a clip's pitch in Melodyne, can be tried.
- The Windows version follows once the Mac version is settled, using the VST3 version of Melodyne.

## 6. Decisions

Decided (2027-01-01): usable for ARA plug-ins that process sound in general, not only Melodyne. Officially supported at first: Melodyne alone.

Approved (2027-01-01):

1. Writing the corrected sound to a file and playing that (3.1).
2. Split and duplicated clips are edited separately afterwards (1.2).
3. Of clips recorded together in a group, only the chosen one changes (1.2).
4. The preview goes through the track's effects (1.1).
5. The other items marked ★.

Not included:

- Official support for other plug-ins than Melodyne. They are added to the list once tested.
- ARA with singing synthesis (Synthesizer V, VOCALOID). Its purpose and use differ, so it would be designed as a separate function.
- VST3 ARA plug-ins (Mac version).
- Operating the plug-in through AI commands. ARA gives the host no way to move notes.
- Editing several tracks together in one window (a function of Melodyne Studio).

## 7. Progress

- 2027-01-01: Looked into the ARA SDK and Melodyne 5.4.2 and measured the table in section 2 with a test host. Wrote the design.
- 2027-01-01: Changed at the user's request from Melodyne only to ARA plug-ins in general. Corrected the wrong statement that no other plug-in could be tried, after looking up those on this Mac.
- 2027-01-01: Design approved. Stage 1 started.
- 2027-01-01: Stage 1 implemented (talking to ARA, rendering, data, saving); there is no user interface yet. Checked with tests built from the app's code: unedited sound identical to the recording (stereo, 44.1 kHz), an edit of +240 cents heard, undo and redo, saving and opening, making lost analyses and sound again, cancelling, a missing plug-in, and combinations with Change Pitch, tempo, splitting and groups. Real vocals and a full disk are not checked.
- 2027-01-01: Added the handling of exceptions, hangs and missing licenses (3.9). Checked with a test plug-in that fails on purpose and with Melodyne while its license file was hidden from it.
- 2027-01-01: Stage 2 implemented. Checked by operating the real Melodyne window from a test program: dragging a note is heard (+240 cents), one edit is one undo step, redo, editing during playback, hearing a held note, moving, splitting and tempo changes shown in the window, saving and opening, removing the edits, and the window closing when recording, when the clip is deleted, when the project is changed and when the setting is turned off. The question of the watchdog and the restart were also tried for real. Not checked: use in the app itself, real vocals, ⌘Z and the space bar, Melodyne's own transport buttons, takes.
- For tests: Melodyne opens at varying vertical positions. A drag at fixed coordinates can miss the note and look as if edits had no effect.
- 2027-01-01: The user checked stage 2 in the app and found no problems. Stage 3 started.
- 2027-01-01: Stage 3 implemented and tested, also with the window open: duplicating, pasting, cutting, splitting, drawing out edges, normalizing, reversing, Change Pitch, gradual tempo changes, taking over from takes, moving unused recordings, optimizing recordings and exporting. Changed: no editing while exporting or optimizing recordings; the window closes. The AI's clip list has `editedWith` (the plug-in's name).
- 2027-01-01: Also fixed an older fault found by these tests. Reversing a mono 32-bit float file (sound made by Change Pitch, following the tempo or ARA, or already reversed) lost up to about 20 ms every 1.4 seconds, because `AVAudioFile` can return fewer frames than asked for. Reversing recordings themselves, and playback, were not affected.
- 2027-01-01: The user checked stage 3 and found no problems. Stage 4 written: manual, release notes, analysis, specification, README and the AI plan. The texts on screen were reviewed in both languages and left as they are.
- 2027-01-01: two findings from the Windows version were checked here. ⌘Z and ⇧⌘Z did nothing in Melodyne’s window (Melodyne takes the keys without doing anything), so `ARAWindow` now gives them to MyDAW’s menu first. The first drag after opening the window becoming two undo steps does not happen on the Mac. Seams now crossfade instead of having fades on both sides (`CLIP_PITCH_PLAN_en.md`, 1.1).
