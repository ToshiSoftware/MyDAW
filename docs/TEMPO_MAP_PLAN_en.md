# Tempo and Time Signature Changes: Development Plan

Written: 2026-12-30. Target version: V6.0 (tentative). Status: direction decided (option B), stages 0–5 implemented (2026-12-30, local commits), with method A (Signalsmith Stretch) for all stretching; the user check and the Windows port remain.

## 1. Purpose and use

- Record and program a song at a fixed tempo, listen to it, then change the tempo or time signature partway through.
- Tempo changes can be steps or gradual (rit., accel.).
- Not covered: fitting bar lines to a performance recorded in free time (tempo detection).

## 2. Specification

### 2.1 Tempo

- A tempo point has a position (in beats), a BPM value (quarter notes, 20–400) and the way it moves to the next point (constant or gradual). The first point always exists and cannot be deleted.
- In a gradual change the BPM moves in a straight line over the beats. After the last point the tempo is constant.
- Points sit on beat positions and follow snap to grid.

### 2.2 Time signature

- Time signature changes go only at the start of a bar. The choices stay the same (1–16 beats, over 4 or 8).
- A change is stored by bar number. When an earlier time signature changes, later ones keep their bar numbers and move.
- Changing the time signature moves no notes, only bar lines and bar numbers.

### 2.3 Display

- A Tempo / Time Signature row can be shown below the ruler, like the chord row. Tempo is drawn as a line, time signatures as labels at bar starts.
- With the arrow tool: double-click an empty place to add a point, drag to change its position and BPM, right-click to type a value, switch between constant and gradual, add a time signature or delete. Everything can be undone.
- The BPM and time signature in the transport bar show the values at the playhead. In a song with changes, editing them there changes the section that holds the playhead.
- The horizontal axis stays time. Bars change width with the tempo, and waveforms are not distorted.

### 2.4 What moves when the tempo changes

| Item | Behaviour |
|---|---|
| MIDI clips, CCs, chords, punch range, song start and end | Follow the beats (as now) |
| Audio clips | Follow the bars and are stretched to the tempo (default, changed 2026-12-30). Clips taken out of stretching either follow the bars or stay in place |
| Volume automation, instrument tracks | Follows the beats |
| Volume automation, audio tracks | Treated like the clips |
| Volume automation, MASTER | Follows the beats |
| Playhead | Stays at the same bar and beat |

- What clips taken out of stretching do is saved in the project and can be changed in the row's right-click menu (default: follow the bars). There is no dialog.

### 2.5 Length of recorded audio (option B chosen, 2026-12-30)

Moving the start of a clip does not change the speed of its contents. When the tempo is changed after recording, recordings in the changed section no longer match the MIDI and the click.

| Option | Description | For | Against |
|---|---|---|---|
| A | No stretching | Less work, sound unchanged | The changed section has to be recorded again |
| B | Audio clips stretch to follow the tempo (keeping the pitch; can be turned off for each clip) | The tempo can change without recording again | Stretching alters the sound a little. Much more work |

How B would work:

- The original recording is never changed. The clip stores the tempo it was recorded at; MyDAW makes a WAV that fits the current tempo map and plays that. There is no real-time stretching.
- Existing clips have no recorded tempo. The tempo before the change is stored when the tempo is first changed. In a song whose tempo changes, the tempo at a clip's place is stored before the clip is edited.
- Stretching is on by default. Only clips with "Stretch to Follow the Tempo" turned off in the right-click menu are left out. Where the tempo equals the recorded one the original file is played, and the metronome mark appears only while a stretched sound is played.
- Clips whose recording cannot be found are not stretched; the others still are.
- Left and right are always stretched together. Tracks recorded with several microphones, such as drums, are processed together under the same conditions to keep them in phase.
- Takes, overlaps, fades and trims move by the same conversion.
- The stretching library must be one that can be distributed with an MIT-licensed app. Candidates will be chosen by listening.
- Small changes (a few percent) should be hard to notice; larger ones are expected to affect drum attacks and decays. Stage 0 decides this by ear.

## 3. Design

### 3.1 Tempo map

- `TempoMap`, an immutable value type, is the only place that converts ticks to and from seconds and to and from bars and beats, and that gives the BPM and time signature at a position.
- Constant section: seconds = beats × 60 / BPM.
- Gradual section of L beats, from b0 to b1 BPM: seconds = 60 L / (b1 − b0) × ln(b1 / b0). The inverse has a formula too. When b0 and b1 are almost equal, the section is treated as constant.
- The start of each section in seconds is computed in advance and found by binary search.
- A song with a single tempo uses today's formula, so its results are identical.
- Every calculation that uses `bpm` and `meter` directly (about 200 places in about 20 files) is replaced. A length converts differently depending on where it is, so it is always computed from its start and end positions.

### 3.2 Playback

- MIDI playback data is made by converting each event's tick to seconds with the map.
- The click no longer uses a fixed interval; the time of each beat comes from the map.
- MIDI recording converts arrival times to ticks with the map.
- Tempo and time signature points cannot be edited during playback and recording (first version).
- Export uses the same data as playback.

### 3.3 Plug-ins

- The render thread only reads an immutable table, without locks or memory allocation. The main thread swaps the table and keeps the old one until the render thread is done with it.
- For each render cycle, plug-ins get the current BPM, time signature, beat position and bar start.
- During a gradual change, MyDelay's synced time keeps moving. How to change it without pitch wobble or noise (gliding or crossfading) will be decided by listening. This also needs a change in MyPlugIn.
- VST3 plug-ins get no tempo today either. That is a separate task and not part of this plan.

### 3.4 Piano roll

- The horizontal axis stays in beats. "Follow the track view" matches the beats at the left and right edges. Across a tempo change, positions in between do not line up exactly with the track view.

### 3.5 Project file

- `bpm` and `meter` keep the values at the start of the song. Changes go in a new `tempoMap` entry, which is left out when there are none.
- V5.6 and earlier open files without checking the format version, so they ignore the changes and lose them when saving. Released versions cannot be fixed; the manual and release notes will say so.
- The new version will warn when it opens a file in a newer format than its own.

### 3.6 MIDI files

- Import: all tempos and time signatures are read, and MyDAW asks once whether to use them. Time signatures that cannot be selected are left out, with a message.
- Export: all changes are written. MIDI files have no gradual changes, so these are written as small steps, one every 1/16 note.

### 3.7 AI control

- New commands list, add, change and delete tempos and time signatures. The present BPM command works as before in songs without changes.

## 4. Concerns and measures

| Concern | Measure |
|---|---|
| Recorded audio does not fit the new tempo | Stretching for each clip (option B in 2.5) |
| A missed replacement shifts only what follows a change | Make `bpm` unavailable for direct use, so the compiler finds what is left |
| Songs without changes behave differently | Compare playback data, exported audio and saved files before and after stage 1 |
| Errors from converting between seconds and ticks | Notes stay in ticks. Round-trip tests with random maps |
| Errors build up in data kept in seconds after many tempo changes | Keep double precision without rounding. Test that reversing a change restores the positions |
| An added time signature renumbers bars and leaves notes off the bar lines | By design; explained in the manual |
| Drawing the ruler and grid becomes slow | Compute only the visible range |

## 5. Stages

| Stage | Contents | Check |
|---|---|---|
| 0 | Stretching prototype: listen to real recordings and choose the method | Listening |
| 1 | Add `TempoMap` and replace all conversions; look and behaviour unchanged | Before/after comparison |
| 2 | Playback, click, recording, plug-ins and saving, including gradual changes | Automatic tests and listening |
| 3 | Tempo / Time Signature row, ruler, transport bar, piano roll, moving clips | By hand |
| 4 | Audio stretching | Listening |
| 5 | MIDI files, AI commands, translations, manual | By hand |

The current state is committed before each stage. The Windows port follows once the Mac version is settled.
