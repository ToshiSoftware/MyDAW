# Clip pitch: development plan

Written: 2027-01-01. Target version: V6.1. Status: approved (2027-01-01), stages 1 to 4 done (awaiting checks)

Raises or lowers the pitch of the selected audio clips without changing their length. The recordings are not changed.

Its main purpose is to correct notes sung or played off pitch, on vocals, guitar and other instruments. The design centers on splitting off the parts that are out of tune and giving each clip a small value such as ±0.2 semitones.

## 1. Specification

★ marks what this design adds to what was agreed.

### 1.1 What it does

| Item | Content |
|---|---|
| Applies to | audio clips, including several at once, clips in group folders and clips in takes. Not MIDI clips |
| Range | −12 to +12 semitones, in steps of 1 cent |
| Keep formants | on or off for each clip; off at first |
| Going back | at 0 the recording is played as it is. Undo works too |

- Keeping the formants changes the character of a voice less when its pitch changes. As a guide: on for vocals, off for drums and instruments playing chords.
- The clip's position, length and gain stay as they are. Fades change only in the following case.
- When the pitch of only one of two split pieces changes, the sound no longer goes on where they meet. The neighbour that was not changed is then drawn out by the length in the automatic fade settings so that the two overlap, and only the upper clip gets a fade at its edge: they cross. (Fades on both sides would fall to silence between them.) When both were changed, the lower one is drawn out. It is less where the recording ends, and at most half of a short changed clip on each side. In a group the neighbours on the other tracks are drawn out alike. A seam with a fade set by hand is not drawn out; only a side without a fade gets one. When the pitch is changed back and the sound goes on again, the drawn-out part and the fade are taken back.
- It can be combined with following the tempo.
- ★ Clips recorded together in a group folder change together, by the same amount, so the microphones keep their phases to each other.

### 1.2 Using it

- The clip's right-click menu gets "Change Pitch…", with the number of clips when several are selected: "Change Pitch… (3)".
- It opens a small window.

| Control | Action |
|---|---|
| Semitones | slider and number field, −12 to +12 |
| Cents | slider and number field, −99 to +99; the main control for corrections. The sum with the semitones is kept within ±12 semitones |
| Keep formants | checkbox; a change is applied at once |
| Reset to 0 ★ | sets both numbers to 0 and applies them at once |
| Apply | converts with the values shown. Each time is one Undo step. Letting go of a slider applies it too, as does Return in a number field |
| Close | drops values that were not applied |

- ★ Apply leaves the window open, so the result can be played, adjusted and applied again.
- ★ The main window can still be played, scrolled and zoomed. The window acts on the clips it was opened for and shows how many there are. Editing clips or Undo closes it, as with Strip Silence.
- The window shows the clip's present pitch, such as "A3 −18 cents", as a guide to how much to correct. It is found in the same way as the base frequency, and is left out when there is no clear pitch, as with chords, or when the pitch moves a lot within the clip. It is also left out for several clips, except one set that changes together in a group. Octaves are counted as in MyTuner (440 Hz is A4).
- ★ When the clips have different values, the number fields are empty and the checkbox shows a mixed state. Apply sets only what was entered, to the same value for all of them. When only semitones or only cents are entered, each clip keeps its own value of the other.
- ★ It can be applied during playback, but not while recording.
- A conversion longer than 0.5 seconds shows its progress and a Cancel button. Cancel takes back that whole Apply.

### 1.3 Display

- A changed clip gets a badge such as "+3" or "−0.2" (in semitones) next to its layer number.
- ★ With formants kept, "F" follows the number ("+3 F").
- Narrow clips leave it out, as they do the tempo badge.
- The waveform is redrawn from the converted sound.

### 1.4 Limits when correcting pitch

- The pitch moves by the same amount throughout a clip. Wavering or sliding within a note stays.
- Clips are best split at breaths or between notes. A change of value in the middle of a held note can be heard at the join.

### 1.5 External control (AI)

- `clip.set_pitch`: `clip`, `semitones` (−12 to 12, decimals allowed), `keep_formants` (when left out it stays as it is; off the first time). Groups are handled as in the window.
- The state lists `pitchSemitones` and `keepsFormants` for changed clips.

## 2. Design

### 2.1 Method

- As with following the tempo, a converted copy is written to `Recordings/Stretched` and played. Neither the recording nor the playback engine changes.
- For a clip whose pitch is changed, not the whole recording is converted but **only the part the clip uses, with 5 seconds to spare on each side** (2.4). Correcting pitch makes many clips with different values from one recording; converting all of it would multiply the disk space and time by the number of values.
- Signalsmith Stretch (MIT), already part of MyDAW, does the conversion. No library is added.
- Tempo and pitch are changed in one pass, so the losses do not add up.
- Every conversion starts from the original recording, so changing the value repeatedly does not add losses.

Why this library (measured 2027-01-01, synthetic sounds, ±3 semitones, with each library's own pitch shifting; later measurements showed that Signalsmith's pitch error can be much larger, which led to the method in 2.5):

| | Signalsmith | Rubber Band R3 | Apple's own |
|---|---|---|---|
| Pitch error | 0–2 cents | 0 | 0 |
| Change of vocal character: formants not kept → kept | about 7 → about 3.5 dB | about 7 → 2.3–5.0 dB | about 7 dB, no setting to keep them |
| Smear before a drum hit | about −29 dB | about −36 dB | about −24 dB |
| License | MIT | GPL or paid | part of macOS, not available on Windows |

### 2.2 Data

- `ClipTempo` gets `pitch: ClipPitch?`. `ClipPitch` holds `cents` (an integer, −1200 to 1200, not 0) and `keepsFormants`. At 0, `pitch` is nil.
- It goes into `ClipTempo` because splitting, duplicating, copy and paste, Undo and using a take already carry that along. A separate property would have to be added to each of them, and one is easily missed.
- `ClipTempo.Rendered` also records the `pitch` its copy was made with, and `start`, where the converted part begins in the recording (in seconds). The part's length goes into the present `duration`. When the `pitch` differs from the current one, a new copy is made.
- Operations that write what is heard to a new recording, such as Reverse and combining takes, include the pitch in the sound. The new clip's `pitch` is nil.

### 2.3 Which copy a clip needs (`refreshStretchedClips`)

| Follows the tempo | Tempo differs | Pitch | Plays |
|---|---|---|---|
| on | yes | none | a stretched copy (as now) |
| on | yes | set | one copy with both changes |
| on | no | set | a copy with only the pitch changed |
| off | — | set | a copy with only the pitch changed |
| — | no, or off | none | the recording (as now) |

- For pitch only, the stretching curve is "the tempos of the recording, offset 0". The same copy then serves wherever the clip is moved in the song.
- Some code takes "plays a copy" to mean "is stretched": the metronome badge on the clip and `stretched` for external control. They will count a clip as stretched only when its curve is not the one above.
- Clips are converted together (`isAlongside`) only when their pitch is the same, too.
- The hash in a copy's file name includes the pitch and the formant setting and, for a changed pitch, the converted part. Copies without a pitch change keep their present names, so existing ones stay in use.
- Making lost copies again (`restoreMissingStretchedFiles`) passes the pitch on, too.

### 2.4 The part that is converted

- The part is what the clip uses ± 5 seconds, within the recording. Its start is rounded down and its end up to whole seconds.
- It is read straight from the original recording. No intermediate WAV with just the cut-out part is written.
- For all times, the part is treated as a recording of its own: `start` is added to the origin of `ClipWarp`, and reading is shifted by `start`.
- Both sides of a split use the same copy as long as their values are the same.
- Among clips converted at the same time, those with the same value and overlapping parts share one copy that covers them all. The sound then goes on without a break where two clips meet, and there are fewer files.
- When only the tempo changes, the copy is made again for the same part.
- A clip's edges can be extended at once as far as the spare part goes. At the end of an edit, if less than 1 second is left on a side where the recording goes on, the copy is made again for the new part. Extending repeatedly reaches the end of the recording.
- Clips converted together in a group share one part that covers them all.
- With the spare part, any irregularity where the conversion begins and ends stays outside the clip.
- Copies that are only stretched, without a pitch change, still cover the whole recording as now.

### 2.5 Conversion (`TimeStretch.cpp`, `ClipStretching.swift`)

- `MyDAWStretchRender` gets the semitones, whether to keep the formants, and the base frequency.
- Resampling changes the pitch, and Signalsmith Stretch brings back the length. Stretching for the tempo happens in the same pass.
- The library's own pitch shifting (`setTransposeSemitones`) is not used, because held low notes come out off pitch:

| Error when asked for ±20 or ±50 cents | Library's pitch shifting | Resampling and stretching |
|---|---|---|
| synthetic tone, 82 Hz | up to 22 cents | 0.00 cents |
| synthetic tone, 220 Hz | up to 8.7 cents | 0.00 cents |
| recorded bass (−20 cents) | median +11.2 cents | +0.02 cents |
| recorded lead guitar (−20 cents) | median +4.6 cents | −0.03 cents |
| recorded vocal (−20 cents) | median +1.8 cents | +0.01 cents |

- Only a change of ±1 cent has no effect, because of rounding in the library. The difference cannot be heard.
- The resampling is a windowed sinc (48 zero crossings, Kaiser β = 9) in `TimeStretch.cpp`.
- To keep the formants it calls `setFormantFactor(1 / ratio)` and `setFormantBase(base frequency × ratio / sample rate)`, where the ratio is 2 to the power of (semitones / 12).
- **The base frequency is always given.** Left to the library's own detection (0), a steady synthetic tone came out broken. For a 220 Hz tone, 160–440 Hz worked well, and 80 or 660 Hz only kept the formants less well.

### 2.6 Finding the base frequency

- MyTuner's `TunerPitchDetector` (YIN) is used on sections spread over the converted part. The base is the median pitch of the sections that have sound (down to −40 dB from the loudest).
- When fewer than half of those sections have a clear pitch, the default of 200 Hz is used.
- Recordings converted together share one value.
- The same part always gives the same value, and it is not saved. A lost copy can so be made again with the same sound.
- In a prototype, vocals, piano, lead guitar and bass were detected. Drums, guitar chords and saxophone fell back to the default. Violin double stops were wrongly taken for 66 Hz, which is too low; the sound does not break then, but the formants are kept less well.

### 2.7 Project file and older versions

- `ClipTempoDocument` gets `pitch`, also in its description of the copy.
- The format version is 10 only when a clip's pitch is changed. Otherwise it stays 8 or 9, and V6.0 opens the file without a warning.
- V6.0 shows its existing "saved by a newer version" warning for a version 10 file. V6.0 does not know which part was converted, so if the file is opened and edited there anyway, the pitch can go back to the original or the sound can shift within a clip.
- Values outside the range are brought into it. An unreadable one counts as no pitch change.

### 2.8 The window

- Built like `SilenceStripWindow`: Space runs the transport, the main window stays usable, and it stays above the main window.
- Apply runs between `beginClipEdit` and `endClipEdit`, and must not close the window itself.
- The progress window and the error message speak of fitting recordings to the tempo. Their wording will be changed to suit pitch, too.

## 3. Points to note

| Point | Details and handling |
|---|---|
| Disk space | A copy is written in 32-bit float. For a 2-second clip it is about 12 seconds long with the spare parts, or about 2.3 MB in 48 kHz mono. Each value tried adds one; unused copies are deleted the next time the project is opened, as now. Free space is checked before converting |
| Time | 60 seconds in stereo take 0.6–0.7 seconds, including reading and writing. 12 seconds take 0.1–0.2 seconds. Long clips that use a whole recording can take a while |
| Sound | Drum attacks smear a little. At ±7 semitones, keeping the formants smeared them more. At ±12 semitones the smear grows to about −18 to −22 dB. With formants kept, the vocal character is off by about 2.4–3.2 dB. At +12 with formants kept, the peaks of synthetic drum hits fell to about half |
| Level | Changing the pitch changes the peaks slightly. The gain of a normalized clip is not adjusted |
| Optimizing recordings | Recordings of clips that play a converted copy are not trimmed, as with stretched clips now |

## 4. Stages

The current state is committed before each stage.

| Stage | Content | To check |
|---|---|---|
| 1 | conversion, base frequency, data, project file | pitch error, length and start position, sound at ±12 semitones; copies without a pitch change keep their name and content; every row of the table in 2.3; the converted part (start and end of the recording, combined with following the tempo, no shift of the sound when it is made again after extending); phases within a group; opening in V6.0 |
| 2 | menu, window, badge | several clips and mixed values, Undo, split, duplicate, paste, takes, Reverse, applying during playback, Cancel, a full disk |
| 3 | external control | range of values, groups, state output |
| 4 | English and Japanese texts, manual, release notes, analysis and specification documents | descriptions match what is shown |

- The Windows version is ported once the Mac version is settled, with the same file entries and the same way of making copies.

## 5. Decisions

Decided (2027-01-01):

1. Signalsmith Stretch is used.
2. The range is ±12 semitones in steps of 1 cent.
3. Formants are only kept or not kept; off at first.
4. It is reached with "Change Pitch…" in the right-click menu.
5. Its main purpose is correcting pitch. Only the part a clip uses, with some to spare on each side, is converted, not the whole recording.

Approved (2027-01-01):

1. Apply leaves the window open so that values can be tried one after another (1.2).
2. It can be applied during playback (1.2).
3. The badge shows "F" when the formants are kept (1.3).
4. The window shows the clip's present pitch (1.2).
5. The other items marked ★.

Not included (can be added on request):

- Moving only the formants, to make a voice fuller or thinner.
- Listening before applying.
- Pitch changes within a clip, and automatic pitch correction.

## 6. Progress

- 2027-01-01: Libraries surveyed and measured. Pages made to compare them by ear, with synthetic sounds and recordings from songs (9 kinds, ±0.2 to ±7 semitones). Draft written.
- 2027-01-01: The user pointed out that the purpose is correcting pitch, and that converting a part cut out with some to spare is better. Changed from converting whole recordings to the method in 2.4.
- 2027-01-01: Design approved. Stage 1 started.
- 2027-01-01: Stage 1 implemented. The library's own pitch shifting turned out to be too far off on low notes, so the method was changed to resampling and stretching (2.5).
  - Passed: pitch, length and start position (within 1 ms), the combinations in 2.3, the converted part and making it again, splitting, Undo, phases within a group (difference below −80 dB), saving and loading, damaged values.
  - Copies without a pitch change have the same name and content as those made by the app before this change.
  - V6.0's code can read a version 10 file and meets the condition for its "saved by a newer version" warning. This was not checked on screen.
  - Not yet checked by ear.
- 2027-01-01: Stage 2 (menu, window, badge) implemented.
  - Passed: entering values (full-width digits, out of range), mixed values, Apply and Undo, duplicate, paste, copying a range from a take, Reverse, split, applying during playback, cancelling a conversion.
  - Not checked: the look of the menu and the badge, a full disk, listening.
- 2027-01-01: At the user's request, added automatic fades where pieces meet (1.1) and applying when a slider is let go (1.2).
- 2027-01-01: Stage 2 committed (Update16 for V6.0). Stage 3 (`clip.set_pitch` and the fields in the state) implemented.
  - The parameter is called `keep_formants`, in line with the other commands. Values are rounded to a cent.
  - Passed: range and invalid values, formants kept from before, 0 going back to the recording, Undo, groups, together with a tempo change, during playback, a missing file, a conversion that fails.
- 2027-01-01: Stage 3 committed (Update18 for V6.0). Stage 4 (manual, release notes, analysis, specification, README, AI control plan) written, together with repeat playback.
- 2027-01-01: Stage 4 committed (Update19 for V6.0). The app's version was raised to 6.1.
- 2027-01-01: seams changed from fades on both sides to a crossfade (1.1, done first in the Windows version): `settlePitchSeams` and `pitchSeams`. All expectations of the Windows test are met, and an export keeps its level through the seams (a noise recording: −1.1 dB at the lowest). Fades made on both sides earlier go when the pitch is put back to 0. When two neighbours got different pitches and are put back one after the other, the sound goes on as before, but the split may stay moved by the length of a fade (the same calculation as on Windows).
