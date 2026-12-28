# Group folders: development plan

Written: 2026-12-28. Target version: V5.4. Status: approved 2026-12-28, all stages implemented

Groups tracks recorded together with several microphones, such as drums, in a folder, so that takes, recording and editing are done on all of them at once. Related: `TAKES_PLAN_en.md`

## 1. Specification

### 1.1 Turning a group on and off

- A folder's row gets a [G] button. While it is on, the folder is a "group folder". It can be switched only while stopped.
- It can be turned on when no track in the folder has takes. Otherwise a message names the tracks that have takes and points to "Duplicate Track Without Takes".
- Turning it off keeps the tracks and takes, which are then operated one by one. If there are takes, the condition is no longer met and the folder cannot become a group again, so MyDAW asks first. Deleting the folder with [×] asks the same.
- Audio tracks and takes in a group have a green square, the colour of [G], before their name (added 2026-12-28 at the user's request). The mixer has none, since its controls are not shared.
- Shared operations cover audio tracks. An instrument track may be in the folder but is operated on its own.

### 1.2 What is shared and what is not

| Area | Shared (applied to every audio track in the folder) | Per track |
|---|---|---|
| Takes | take mode on, add, delete, show / hide, R, S, Copy to Track | height of a take's row |
| Recording | the track's R, I (input monitoring) | input channel, mono / stereo |
| Clips | select, move, trim, split, delete, duplicate, copy and paste, mute, layer order, gain, fade length and curve, Normalize, Reverse, Strip Silence | importing an audio file |
| Time range | select, delete, crop, split, copy | automation dots |
| Mixer | (none) | volume, pan, M, S, plug-ins, sends, output, [A] |
| Track | (none) | name, colour, height, order, delete, duplicate |

- The mixer stays per track because balance and tone are set for each microphone. To move several at once, use the existing ⇧-click channel selection and the folder's M and S.
- For switches (R, I, S, mute) all tracks take the new state of the one operated.
- One shared operation is one Undo step.
- When a group is turned on and R or I differs between tracks, it goes off on all. A track that comes into a group takes the group's R and I.

### 1.3 Which clips go together

- A clip's partners are the clips on the group's other tracks, in the same row (the track itself, or the take with the same number), whose start and end times are the same (within 1 ms). Clips recorded together always are.
- Selecting a clip shows its partners selected too, so what will change is visible beforehand.
- A clip without partners (a file imported to one track, for example) is edited alone. Operations on a time range, or on several clips at the playhead, are applied to each track by time.
- If clips do not start or end together when the group is turned on, MyDAW asks and then fills them with silence to make clips of the same length (decided by the user 2026-12-28).
  - Clips that overlap in time form one set, which becomes as long as from its earliest start to its latest end. Several clips on one track become one. A track with no sound there gets a silent clip. A track without any clip stays empty.
  - Sets that already match are left alone. New files are named `Align_track name_…`; the originals are not changed. One Undo brings the clips back (the group stays on).
  - A single clip that is extended keeps its gain and mute as settings; its fades become part of the audio. When several are joined, gains, fades and overlaps become part of the audio and muted clips are left out.

### 1.4 How values are matched

| Operation | Method |
|---|---|
| Fade length and curve | all get the same value |
| Trim | all edges move by the same time (original differences within 1 ms stay, so the phase does not change); all stop where the first one reaches the end of its audio |
| Gain | all change by the same number of dB (differences are kept); a clip at -∞ stays there unless the operated clip started at -∞ too |
| Normalize | all change by the same number of dB, bringing the loudest clip to 0 dBFS (the microphone balance is kept) |
| Strip Silence | only parts silent on every track are removed, and all are cut at the same places |
| Move | in time only, all by the same amount; not up or down (also when copying by ⌥-drag) |
| Paste | within the same group, each clip returns to its own track, in the current row (track or take); not outside the group or in another group |

### 1.5 Takes

- TAKE on one track turns take mode on for all (asked once). From then on all tracks have the same set of take numbers.
- R of a take turns on R of the same number on every track, and one recording goes to that number on all of them. S works the same way.
- A range selection extends to the take with the same number on every track. Copy to Track and [↑] copy each to its own track.
- The copy is made if at least one track has sound in the range. A track without sound gets a silent clip, so that older audio underneath is not heard.
- If one copy fails, no track is changed.

### 1.6 Moving tracks in and out

- A track with takes cannot be put in a group.
- A track without takes put in a group that has takes gets empty takes with the same numbers; its clips stay on the track. Take mode cannot be turned off, so MyDAW asks first. Only while stopped. A track newly added inside the group gets the same set without asking.
- A track can be taken out. One with takes cannot come back, so MyDAW asks first.
- Deleting a track deletes that track only.

### 1.7 Duplicating without takes

- The right-click menu of a track with takes gets "Duplicate Track Without Takes". "Duplicate Track" still copies the takes.
- The copy is an ordinary track (take mode off) with the clips on the track itself, settings, plug-ins, sends and automation. Audio already copied to the track stays; only the takes are left out.
- The copy's R is off. The "TAKE 01" label on its clips is removed, since there is no such take.
- For a track in a group, the copy goes right below the folder, outside it.
- A folder's menu gets "Duplicate Folder Without Takes" too. It makes eight tracks with takes ready for a group in one step. The new folder's [G] is off.

## 2. Design

1. **Data**: only `TrackFolder.isGroup` is added. Clips and takes carry no mark; partners are found each time by 1.3 (if several lie at the same place, by layer order). A stored link would have to survive splitting, duplicating, pasting, Undo and saving in older versions, which is fragile.
2. **New file `ProjectState+FolderGroup.swift`**: `groupLanes(of:)` (same row on each track), `groupPartners(of:on:)` (partner clips), `setGroup`, and the check of the take sets. Outside a group they return only the track or clip itself, so existing behaviour does not change.
3. **Widening the selection**: `selectClip`, `toggleClipSelection`, `updateMarquee` and `updateTimeSelection` also select the partners. The right-click menu, Delete, ⌘T, ⌘D, ⌘M, ⌘C and horizontal moves already act on the whole selection and so become shared. Bring to Top raises the partner on each partner's track. Automation dots are picked from the range before it is widened.
4. **Handles**: fades, curves, gain and trim are changed directly on one clip by `AudioClipView`. This moves to a group clip edit in `ProjectState`, which remembers the partners and starting values when a drag begins and keeps them until it ends (the same idea as `MixerGroupEdit`). External control uses it too.
5. **Takes**: `turnOnTakeMode`, `addTake`, `deleteTake`, `toggleTakesShown`, `toggleRecordArm` and `toggleSolo` change every track first and then update the engine once. For S during playback all playback plans are built first and then switched one after another (at most one buffer apart).
6. **Recording**: capture is unchanged (all tracks use the same start time). When a recording ends, clips that differ slightly in length are cut to the shortest.
7. **Copying**: the clips for all tracks are made first and placed as one edit only when all are ready. On failure the files made are deleted.
8. **10 ms seam fades**: their shape (linear or automatic) is decided per track and could differ between microphones. In a group they are linear only when every track meets the condition for it.
9. **External control (AI)**: `group` in `folder.set`, `without_takes` in `track.duplicate`. `clip.*`, `range.*` and `take.*` apply to all tracks, as in the UI, and return the tracks that changed. Their descriptions say not to repeat the command for each partner.

### 2.1 Saving and older versions

- Folders get `isGroup` (off when absent). The format number stays 8.
- 5.3 and earlier can open the project (tracks are operated one by one). Saving there drops the mark, and if there are takes the folder cannot become a group again in 5.4.
- On opening, the tracks' sets of take numbers are compared; if they differ, the project opens with [G] off.

## 3. Stages

| Stage | Content | To check | Status |
|---|---|---|---|
| 1 | Duplicating without takes, [G] button, condition, saving, moving tracks in and out | messages, reopening, saving in 5.3 | done |
| 2 | Shared clip and range editing (no takes) | fades, trim, gain, move, paste, one Undo step, no change outside groups | done |
| 3 | Take mode, add, delete, show / hide, R and S, recording | recording 8 tracks, punch-in, S during playback, equal clip lengths | done |
| 4 | Copy to Track | phase between microphones (no difference before and after), silent tracks, Undo | done |
| 5 | AI commands, manual, release notes, analysis documents, version 5.4 | shared operations from the AI | done |

The Windows version is ported once the Mac version is settled.

## 4. Not included

- Editing one track alone for a moment (shifting one microphone, for example). Turning the group off allows it, but with takes it cannot be turned on again. If needed, [G] could be made to pause the group.
- Nested group folders, or one track in several groups.

## 5. Decided (2026-12-28, all as proposed)

1. Whether the mixer (volume, pan, M and S, plug-ins) stays per track (1.2). Proposed: yes.
2. Whether Normalize keeps the microphone balance (1.4). Proposed: yes.
3. Whether to add "Duplicate Folder Without Takes" (1.7). Proposed: yes.
4. Whether to add pausing (4). Proposed: not at first.

## 6. Progress

- 2026-12-28: design written. The user decided all four points of section 5 as proposed.
- 2026-12-28: stage 1 implemented (build 5.3.20261228.1726). Model behaviour, saving and reopening, and reading and writing in 5.3 checked with a test program; the UI has not been checked. Until stages 2 and 3 are done, edits and take operations in a group are not shared yet. External control's `track.move` answers with an error saying why a track cannot go in.
- 2026-12-28: stage 1 confirmed by the user. Committed (Update6 for V5.3).
- 2026-12-28: stage 2 implemented (build 5.3.20261228.1750). Selection, ranges, fades, curves, gain, trim, moving, splitting, mute, layer order, duplicating, pasting, Normalize, Reverse, Strip Silence and Undo checked with a test program; mouse operation in the UI has not been checked. A take's range selection is widened to all tracks in stage 4; external control's `clip.*` and `range.*` follow in stage 5.
- 2026-12-28: filling unaligned clips with silence added (build 5.3.20261228.1804). Checked with a test program: the sound is the same before and after, Undo, and nothing changes when a file is missing.
- 2026-12-28: stage 2 confirmed by the user. Committed (Update7 for V5.3).
- 2026-12-28: at the user's request, clips of a group are moved and copied inside it only: drags go sideways only, and they are not pasted outside the group.
- 2026-12-28: that change confirmed by the user. Committed (Update8 for V5.3).
- 2026-12-28: stage 3 implemented (build 5.3.20261228.1856). Take mode, adding, deleting, showing and hiding, R, I, S and reopening checked with a test program on a group of 8 tracks; real recording, punch-in and S during playback have not been checked.
- 2026-12-28: stage 3 confirmed by the user, including real recording, punch-in and S during playback. Committed (Update9 for V5.3).
- 2026-12-28: stage 4 implemented (build 5.3.20261228.1909). A take's range selection is widened to the same take number on every track, and Copy to Track works on all tracks as one step. Checked with a test program. When the audio files and the project have the same sample rate (48 kHz), there is no difference before and after copying. When they differ (48 kHz files played at 44.1 kHz), a clip written to a new file, because of a fade for example, can shift by up to about one sample of the source file. This comes from how playback already worked: rate conversion starts at a whole sample of the source file. The UI has not been checked.
- 2026-12-28: stage 4 confirmed by the user. Committed (Update10 for V5.3).
- 2026-12-28: the green square before the names of tracks and takes in a group added (build 5.3.20261228.1922). Confirmed by the user, committed (Update11 for V5.3).
- 2026-12-28: stage 5 implemented (build 5.4.20261228.1937). The AI commands checked with a test program (turning a group on and off and the confirmations, `clip.*`, `range.*`, `take.*`, R, moving tracks in and out, duplicating without takes, one undo step, unchanged behaviour outside groups). Fixed an older bug: `track.move` did nothing when putting a track into the folder right above it. Manual, release notes, README, analysis, specification and AI control plan updated.
- 2026-12-28: stage 5 confirmed by the user. A tip on the difference between folders and groups added to chapter 3 of the manual. Committed (Update1 for V5.4). The Windows port remains.
