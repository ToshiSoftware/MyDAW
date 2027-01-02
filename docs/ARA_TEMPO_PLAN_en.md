# Tempo Following of Singing Instruments (ARA Bridge): Development Plan

Written: 2027-01-01. Target version: V6.2. Status: approved (2027-01-01).

A singing instrument on an instrument track is to follow the tempo and time signature changes of the song by itself, gradual ones included.

The mechanism is a general part, "a connection that gives the song's tempo through ARA". Only one product ("the singing instrument" below) is tested and officially supported at first.

★ marks what this design adds to the request.

## 1. Specification

### 1.1 Use

1. Put the singing instrument on an instrument track as before. Nothing else is needed.
2. MyDAW's tempo and time signatures appear in the singing instrument's tempo and meter rows, and again whenever they change.

Requirement: the singing instrument's ARA plug-in is installed too.

### 1.2 Rules

| Situation | Behaviour |
|---|---|
| Tempo typed into the singing instrument | Replaced by MyDAW's |
| A track that should not follow | Turn off the ARA bridge button at the top right of the singing instrument's window. This is saved with the project |
| Playing, recording, exporting | Nothing is sent until it stops (3.3) |
| No ARA plug-in | As before (stays at the first tempo) |
| ★ ARA turned off in Settings | No connection. Tempos already received stay |
| ★ Another DAW uses the bridge | No connection, and a notice (3.4) |

The project format does not change. The singing instrument saves the tempo it received in its own state.

### 1.3 Out of scope

- Editing vocal clips directly in the singing instrument (full ARA mode).
- Other singing synthesizers. One has a similar mechanism, but according to its official FAQ, ARA on the Mac works only in the VST3 version, while the Mac version of MyDAW uses ARA through AU. A candidate for later.

## 2. Findings

The singing instrument (AU) was run on this Mac in a test program outside MyDAW (2027-01-01). The official manual refused automated reading and has not been read. What follows was seen in the actual behaviour.

### 2.1 How it works

- The instrument (`aumu SVS2 Dtnc`) follows the DAW's position in seconds, but counts bars with a tempo table of its own. After a tempo change in the song, its bars are off.
- When the ARA version (`aumf SV2A Dtnc`) runs in the same process, it passes tempo and meter on to the instrument. The two talk over a connection inside the Mac (localhost, port 40219).
- Needed: an ARA document, the plug-in bound to it, and one clip (silence will do). With a document alone, or without a clip, they did not connect.
- Not needed: showing the ARA version's window, or rendering with it.

### 2.2 Results

| Tried | Result |
|---|---|
| 120→60 BPM at one point | Follows; the playhead agrees |
| 120→60 BPM over 16 beats, sent every 1/4 beat | Follows. Beat times differ by at most 0.5 ms (calculated). The singing keeps to the beats |
| Every 1/16 beat (258 points) | Accepted. At most 0.03 ms (calculated) |
| Meter changes (4/4→3/4, 5/4) | Received |
| Compared with the tempo typed in by hand | The same waveform, shifted as a whole by a constant time (see below) |
| 3 tracks | One transmission reaches them all; all three sing the same |
| Playing from mid-song | On the beats |
| After closing the connection | The tempo stays |
| Bridge button off | The tempo does not change |

- A tempo sent before the instrument exists is lost. Sent afterwards, it arrived within 0.3 s.
- The singing instrument's singing can be 0–21 ms late as a whole. This depends on the buffer size, also happens without the bridge, and is constant within a song, so it has nothing to do with following the tempo.

### 2.3 Problems found

- **Sending during playback interrupts the singing**: for about 0.5 s when the tempo changed, and about 2 s when the same tempo was merely sent again. Presumably the voice is made anew.
- **The tempo of another DAW's song can arrive.** There is one connection point for the whole Mac. With two programs running, the singing instrument in the second one received the first one's tempo. This can happen even if MyDAW does not use the bridge but another DAW does.

### 2.4 Not yet known

- Behaviour inside MyDAW, and exporting.
- Whether the singing has gaps when playing or exporting right after a tempo change.
- Whether the singing instrument's play button can operate MyDAW. In the test a click produced no request; the reason is unknown.
- Speed with large songs and many vocal tracks.
- The VST3 version of the singing instrument, and Windows.

## 3. Design

### 3.1 Parts

| File | Contents |
|---|---|
| `Sources/Audio/ARATempoBridge.swift` (new) | Opens and closes the connection, sends the tempo |
| `Sources/Audio/ARAPluginCatalog.swift` | Adds the list of supported pairs (instrument and ARA plug-in), apart from the plug-ins for editing clips |
| `Sources/Audio/ARAClipEditor.swift` | The part that makes the tempo table (`passSong`) becomes shared |
| `VST3Host/ARAHost.{h,mm}` | Adds a function binding the plug-in without a window or sound |
| `Sources/Audio/AudioEngineManager.swift` | Reports instruments loaded and removed |

There is one ARA document, shared by all singing instrument tracks. The silent clip is internal and appears neither on screen nor in files. Nothing is placed in the audio path, so playback costs no more.

### 3.2 Tempo table

- Gradual sections are divided every 1/4 beat. For Melodyne it stays at one beat.
- At most 1024 points per section; longer sections get wider steps.
- The time at each point comes from `TempoMap`, so errors do not add up.

### 3.3 When to send

1. 0.5 s and 2 s after a supported instrument has loaded; the second in case the connection was slow.
2. 0.3 s after the tempo or meter changed, waiting while it keeps changing. The same for undo and redo.
3. Never while playing, recording or exporting: once it has stopped. The song's tempo cannot be edited while playing or recording, so there is normally no wait.
4. Not when the tempo is the one sent last and there is no new instrument.

### 3.4 Competition with other DAWs

- Before connecting, check whether the connection point (localhost, 40219) is free. If not, do not connect, and say so once.
- Wording (draft): "Another app is using the singing instrument's ARA bridge. The singing instrument may take the tempo of that app's song. Quit that app, then open the project again."
- The notice does not block anything.
- When MyDAW was first and another DAW opens later, MyDAW cannot tell. This goes into the manual.

### 3.5 When things go wrong

- ARA calls are made on the main thread and exceptions are caught. They are watched by the same watchdog as Melodyne (`ARAWatchdog`).
- After an exception in the plug-in there is no connection until MyDAW restarts. The instrument goes on working.
- The ARA item in Settings covers the bridge too, and the watchdog's "Restart with ARA Off" stops it as well. Its wording speaks only of editing clips and will be changed.

### 3.6 Rejected

| Method | Reason |
|---|---|
| MyDAW rewrites the tempo in the singing instrument's saved state | Relies on a private format. The plug-in's state would be reloaded at every change, which may lose work in progress |
| The user prepares an audio track and a clip (as in other DAWs) | Extra work that MyDAW can spare the user |

## 4. Stages

| Stage | Contents | Checks |
|---|---|---|
| 1 | Connection, sending, the list of pairs | Sudden and gradual changes, meters, several tracks, switching projects, undo |
| 2 | Playback and export, the notice, Settings, failures | Playing and exporting right after a change, another DAW at the same time, large songs |
| 3 | Manual, release notes, specifications (both languages) | |
| 4 | Port to Windows (VST3) | On the PC |

The current state is committed before each stage. The user checks after stages 1 and 2.

## 5. Decisions (2027-01-01)

1. A tempo typed into the singing instrument is replaced by MyDAW's without asking. MyDAW's tempo never changes. Switch the bridge off in the singing instrument for tracks that should keep theirs.
2. The target version is 6.2. Nothing is added to 6.1.

## 6. Progress

- 2027-01-01: investigation and tests; this plan written.
- 2027-01-01: stage 1 written (`ARATempoBridge.swift`, `MyDAWARAOpenBridge`); version raised to 6.2. Checked with MyDAW's own code and the real singing instrument: opening, sudden and gradual tempos, meters, undo and redo, dragging, nothing sent during playback, ARA off and on, saving and opening again, 3 tracks, switching projects, deleting and adding the track. Awaiting the user's check; not committed.
- 2027-01-01: the tests showed two older faults that have nothing to do with the bridge; both fixed.
  - In a fast export, the singing was out of place in songs whose tempo changes midway (+167 ms, −71 ms). The render starts 0.5 s before the song, where the beat was reported as negative but the sample position as 0. The sample position is now negative too; every beat is then within −11 to +10 ms.
  - A fast export could hang. The singing instrument waits inside its render until the voice is made, which needs the main thread, while the meter update there waited for the engine's render. The engine is no longer asked during an export, and cancelling or quitting waits without stopping the main thread.
- Left for stage 2: when playback or an export begins within 0.3 s of a tempo change, the change is not sent until it ends. Likely with AI commands.
- Known: switching projects every 2 seconds, the singing instrument crashed twice inside its own code (1 of 40 runs that never opened the bridge, and once after the bridge was closed, in another place). No cause was found in MyDAW. The singing instrument sometimes takes about 6 s to be disposed of (a wait of its own).
- 2027-01-01: at the user's request, stage 1 was ported to Windows ahead of time (part of stage 4). Checked on the Mac with the Windows source and the VST3 version of the singing instrument; the build and checks on the PC are still to come.
  - The two faults above: the singing is not out of place in the Windows version. The hang did not occur there, but the wait was of the same kind and was changed as a precaution.
  - In the Windows source, switching projects crashed inside the singing instrument every time (an older fault, without the bridge too): the new instance was rendering while the old one was being disposed of. The old ones now go first.
- 2027-01-01: everything up to stage 1 committed (crossfade and ⌘Z in 6.1, the singing instrument part in 6.2). Stage 2 written.
  - When playback or an export begins right after a tempo change, the change is sent first and the start waits until it has arrived (about 0.45 s at most, about 1 s with a new instrument). Without a change there is no wait.
  - When another app holds the port, the bridge is not opened, and a small window that does not block the app says so once. After the port is free, opening the project again connects.
  - The bridge's calls are now watched by `ARAWatchdog` too. The setting reads "Use ARA plug-ins for pitch correction, voice synthesis and more" (Japanese wording given by the user).
- 2027-01-01: one more older fault fixed. When a singing instrument was disposed of right after another instrument was added (within about 1 s), one that stayed crashed (nearly every time under load). It has nothing to do with the bridge. A removed instrument still leaves the engine at once, but is disposed of only when no instrument is being built and 3 s have passed since the last one was. After the fix: none in 12 runs with 144 deletions. The rare crash when switching projects probably has the same cause, but it could not be reproduced, so this is not confirmed.
- Open: the Melodyne tests failed once, when run beside the singing instrument tests right after a build; Melodyne answered that it was not available. It did not happen in the 6 runs after that (3 alone, 2 beside the singing instrument, 1 under load). The cause is unknown.
- 2027-01-01: the crash above, when deleting right after adding, also occurs with the Windows source (6 of 6 runs, tested on the Mac). Not fixed yet; to be fixed with the port of stage 2.
- 2027-01-01: stage 3 written (manual, release notes, README, analysis, specification). Build 6.2.20270101.1609, checked by the user without problems; only the wording of the setting was changed after that.
- 2027-01-01: changes after the handover from Windows.
  - **No product name** (the user's instruction): the manual, release notes, README, documents and source describe the singing instrument by what it does. This plan's file was renamed too. The name in the notice about another app comes from the plug-in at run time.
  - The rule for disposal was made anew: waiting for 3 s was not enough. When the newer of two instances was removed, the one that stayed crashed every time, however long the wait (the AU on the Mac; with the VST3, whichever was removed). The one that stays seems to go on referring to the one that is gone. So a removed singing instrument is no longer disposed of but kept, set back to the state it had when new, and used for the next track that wants one. They are disposed of only 3 s after none is in use any more. Its view and window are handed over too (it makes its view only once).
  - A kept instrument is ready at once, so pressing play while a project loaded could play it at the tempo in its saved settings, which are restored a little later. Playback now waits (3 s at most) until the singing instruments have their settings, and the tempo is always sent after they were restored.
  - Tests: no crash in four kinds of run, among them removing the newer one, which crashed every time before. After repeated adding and deleting, a reused instrument is empty and its window opens.
  - Results on the PC: stage 1 passed. The published 6.0 did not crash there when switching projects, and deleting right after adding did not crash even before the fix (144 times). This differs from the tests on the Mac, so the Windows release notes do not mention it.
