# Takes: Development Plan

Written: 2026-12-27. Target version: V5.2. Modelled on Pro Tools playlists, but not the same.

## 1. Specification

### 1.1 Take mode and takes

- Audio tracks get a TAKE button. Off, everything works as before. Once on, it cannot be turned off (MyDAW asks first).
- Turning it on creates two takes below the track. The track's clips move to take 01 and the track becomes empty. The undo history is cleared; otherwise undo could bring the clips back on the track while the take keeps them.
- Numbers run from 01 to 99. [+] on the track adds a take and [×] on a take deletes it (asks first; one always stays). The others keep their numbers. A new take gets the number after the highest one, or the lowest free one once 99 is in use.
- A triangle button shows and hides the takes. They are indented like tracks in a folder.
- Channel mode, input, I, volume, pan, plug-ins, sends, [A] and colour are the track's. Takes have none of their own.
- A take's row starts at half the normal height and can be resized on its own.

### 1.2 Recording and playback

- R on a track in take mode cannot be pressed. Only one take's R is on at a time, the last one pressed, and recording goes to that take. The track's R is lit red while a take is armed.
- Only one take's S is on at a time. While it is on, that take plays instead of the track, through the track's plug-ins and fader. It is independent of the track's S. A muted track stays silent.
- S is released when the takes are hidden, also by closing the track's folder. It is not saved.
- When a recording ends, S of the recorded take goes on by itself (not while the takes are hidden).
- Exports contain what is heard, so a take whose S is on is exported.

### 1.3 Range selection and copying to the track

- The upper half of a take edits clips as before; the lower half selects a range, shown inverted, within one take.
- Copy to Track in the right-click menu, or the take's [↑], copies the range to the track.
- The copy goes on top of any clips already there (10 ms fades at the joins). Only clips are copied, not silence (changed 2026-12-30).
- A range filled by one unedited clip becomes a new clip on the same file. With edits (gain, fades, overlaps, mutes) or gaps, a 32-bit float WAV is rendered with the same calculation as playback.
- The new clip is independent of the take.

## 2. Design

1. **Data**: `TrackKind.take`, with the track in `parentTrackID` and the take number in `outputBus` (`takeNumber`). Takes are in `rows` and `tracks`; `rowsDidChange` keeps them right below their track in number order. Undo, saving, moving unused files and optimizing recordings therefore cover them automatically.
2. **Engine**: takes are not channels; `AudioEngineManager.channels(_:)` leaves them out at the entry points. S works by making the track's `TrackPlaybackPlan` from the take's clips.
3. **Recording**: capture and file writing keep using the track's ID; only the clip is added to the armed take.
4. **Range selection**: a transparent layer over the lower half of the lane, using the existing `TimeSelection`. Fade curve handles are kept in the upper half.
5. **External control (AI)**: `take.*` commands. Takes are not counted in track numbers.

### 2.1 File format (v8) and earlier versions

- MyDAW 5.1 and earlier read `take` as an audio track and save it as `audio`, but write `parentTrackID` and `outputBus` back. The new version turns an `audio` track with a `parentTrackID` back into a take (`ProjectState.takeNumbers(in:)`).
- Takes are saved muted and named "Track name 01", so that they do not all play at once in 5.1 and earlier.
- A take whose track was deleted there becomes an ordinary muted track. Whether the takes were shown, and R, are lost.
- V3.x and earlier do not know `parentTrackID`, so takes saved there do not come back as takes. The Windows version has not been checked (to be done before porting).

## 3. Stages

| Stage | Content | To check | Status |
|---|---|---|---|
| 1 | Data, saving, turning take mode on, rows, show/hide, add/delete | Reopening, folders, duplicating, files saved by 5.1 | Done |
| 2 | R and S on takes, recording and playback | Recording position, punch-in, switching S while playing | Done |
| 3 | Upper/lower halves, range selection, inverted display | Low rows, zoom speed | Done |
| 4 | Copy to Track | Take and track sound the same, undo | Done |
| 5 | AI control, manual, release notes, analysis docs | Track numbers in AI control | Done |

The Windows version is ported once the Mac version has settled.

## 4. Progress

- 2026-12-27: plan decided; stage 1 implemented and confirmed by the user.
- 2026-12-27: stage 2 implemented. The track holds `armedTake` and `soloedTake`; playback uses `playedClips` and recording `recordingTarget`. The armed take is saved by number (`armedTakeNumber`), S is not saved. Recordings are named "Track name_01_…".
- 2026-12-27: S now goes on after recording (decided with the user: a new recording could not be heard on playback, which was confusing).
- 2026-12-27: stage 3 implemented. `TakeRangeArea` lies over the lower half; the inversion is drawn with difference blending (`.blendMode(.difference)`). A range started in a take stays in it, and one started on a track leaves out the takes in between.
- 2026-12-27: stage 3 confirmed by the user; the pointer over the upper half is now an open hand.
- 2026-12-27: stage 4 implemented. The mixing for playback moved to `TrackPlaybackPlan.mix`, which also makes the copied file (`Copy_Track name_01_…`). It is mono when every file in the range is mono. A range without any clip to hear cannot be copied.
- 2026-12-27: stage 4 confirmed by the user. Added: Shift keeps the time while dragging clips (MIDI too); take headers read "TAKE 01"; clips on a track show the take they came from (`AudioClip.sourceTakeNumber`, saved; also set for clips dragged or pasted from a take).
- 2026-12-27: the additions to stage 4 confirmed by the user. Stage 5 implemented: `take.*` commands, takes in `clip.*` / `range.*`, manual (chapter 7), release notes (5.2, not released), analysis docs. The commands were run on a copy of a recorded project.
- 2026-12-27: stage 5 confirmed by the user; figures added to the manual; version raised to 5.2. The Windows port remains.
- 2026-12-30: Copy to Track lays the take's clips on the track as they are instead of writing a new file (approved by the user, to be taken back if impractical). A written file was stretched separately from the take when the tempo changed, so its waveform differed. A silent clip (`Silence_…`) goes below only where the range has gaps or fades and older clips lie under it.
- 2026-12-30: no silent clip is added any more; only clips are copied (decided by the user, same as Windows). Where the range has no clip, the track's older clips are heard.
