# MyDAW Release Notes

[日本語](ReleaseNotes_jp.md)

Download: [Releases](https://github.com/ToshiSoftware/MyDAW/releases) (`MyDAW.zip`)

Release dates before 4.0 are estimated from the development records.

## Changes in 6.2 (Latest)

Released: 2027-01-02

- **Copy and paste the dots** of pitch bend and control changes in the piano roll's lower lane (⌘C, ⌘X, ⌘V). The first dot lands on the playhead.
- Added **swing to the quantize**: Quantize Swing sets how late the off-beats fall (0% straight, 33% a triplet feel, 50% dotted).
- The default velocity and the quantize strength and swing in the piano roll's left panel now have **sliders**.
- The **chord track can be shown over the piano roll** and edited there. It is always the same as the one in the track view.
- Added a button to the piano roll that shows **notes outside the chord in red**.
- The piano roll's Snap to Grid button is now **orange** while on, like the snap button in the transport bar.
- The piano roll's Qtz button is now orange whenever there are notes to quantize.
- **MIDI clips now work like audio clips**: drag the upper half to move the clip, the lower half to select a time range. ⌘T then splits at both ends of the range, and the range can be deleted, copied and so on.
- Fixed MyDAW sometimes hanging when the input or output device was changed in the settings with a project open.
- **Instruments that take the tempo through ARA**, such as singing synthesizers, now follow MyDAW's tempo and time signature automatically, including changes during the song and gradual ones. The ARA plug-in (AU) of the same product has to be installed as well. A tempo entered in the instrument is replaced.
- Fixed singing synthesizers sometimes singing out of place in fast exports of songs whose tempo changes midway.
- Fixed fast exports of songs with a singing synthesizer sometimes stopping midway and never finishing.
- Fixed MyDAW sometimes quitting when one of several tracks with a singing synthesizer was deleted.
- Fixed 44.1 kHz and 88.2 kHz being shown as "44 kHz" and "88 kHz" in Settings and the transport bar.
- When a plug-in stops responding and the export cannot be cancelled, MyDAW now offers to save the project and restart. Before, it could freeze without a chance to save.
- Fixed plug-ins not going back to the saved settings when the open project, or a copy of it made with Save As, was opened again. Later changes to their settings could then be missing from the saved project.
- Dragging the start or end of a clip where it was split now **moves the neighbouring clip's edge with it**, without adding a fade. If there is a fade at the cut, or the volumes differ, only the dragged edge moves.
- When the volume of only one piece of a split clip is changed, the cut now becomes a **crossfade** automatically, so the level no longer jumps.
- When an older copy of MyDAW was left on the Mac, double-clicking a project file could start that one. The newer one is now chosen.
- When Repeat is on while recording, its button and the range on the ruler are now shown in grey, as recordings do not repeat.
- Where clips overlap, the **left and right edges of the lower clip can now be dragged** even where they lie under the upper one. MIDI clips work the same way.

## Changes in 6.1

Released: 2026-12-31

- The **pitch of an audio clip can be changed** without changing its length, in semitones and cents (hundredths of a semitone): Change Pitch… in the right-click menu. Use it to correct notes that are slightly out of tune. The character of a voice can be kept. The recorded files are not changed.
- Audio clips can be **opened in Melodyne to correct the pitch note by note** (ARA support): Edit with ARA in the right-click menu. This needs the AU version of Melodyne, sold separately. The edits are saved with the project and the recorded files are not changed. It can be turned off in Settings.
- Added **repeat playback**: the Repeat button to the left of Play plays a range again and again without a gap. It uses the same range as the punch-in, so turning one on turns the other off. Recordings and exports do not repeat.
- Right-click a selected range to choose **Repeat This Range** or **Punch This Range**.
- The range on the ruler shows "PUNCH" only while punch is on, and "REPEAT" only while repeat is on.
- The **Snap button blinks** while the mouse moves something on the beats, such as a clip or a range selection.
- Fixed very short gaps in mono sound when reversing a clip that was already reversed, or one stretched to follow the tempo. For a clip that already has gaps, undo with ⌘Z or reverse the original recording again.
- Fixed the Delete key in a plug-in or other window sometimes deleting the selected clips.

**Opening in an older MyDAW**: a project with clips whose pitch was changed gives a warning in MyDAW 6.0 (earlier versions may give none). If you edit it there anyway, the pitch may go back or the sound may shift. The same goes for projects with clips edited in Melodyne; saving one in an older MyDAW loses those edits.

## Changes in 6.0

Released: 2026-12-30

- The **tempo and time signature can change during the song**. Choose Show Tempo Track in the + menu to see them under the ruler. Gradual changes (rit., accel.) are possible.
- When the tempo changes, recorded audio clips are **stretched to follow it** at the same pitch. This can be turned off for each clip in its right-click menu. The recorded files are not changed.
- When the tempo changes, audio clips and automation now move with their bars.
- The chord track is now **shown or hidden** instead of deleted. Hiding it keeps its chords.
- MIDI files are read and written with their tempo and time signature changes.
- Fixed: the shown time selection did not follow when the height of a track or take was changed.
- Importing a MIDI file can be undone with ⌘Z.
- Copying a range of a take to the track now **places the take's clips as they are** instead of making one clip of them. The copy stays the same as the take when the tempo changes. Only clips are copied, not the silence around or between them.
- **Drag the lower half of an audio clip's waveform to select a range**, and the upper half to move the clip. A range cut out with ⌘T goes to the top layer.
- The pointer is an **open hand** over the upper half of an audio clip and while you drag the clip. The clip moves only sideways until the pointer leaves its track.
- Fixed the pointer sometimes staying an arrow over the lower half of a take instead of the text pointer.
- **R, M, S and I are now to the right of the track name** in the track header, so they can be pressed even at the smallest track height. TAKE and Mono / Stereo moved to the row below.
- Dragging the lower half of a waveform now **starts the range selection at once**, and very short ranges can be selected at high zoom.
- Fixed ⌘T on a range shorter than 20 ms removing that part of the audio, or not cutting at all. Clips can now be as short as 0.1 ms.
- The fade of a clip lying under another one can now be changed while part of the fade shows.
- **Fades are added automatically** where the sound would break off when a clip is moved onto another one, moved away or deleted. Set their length and shape with Fade Shape Settings… in the right-click menu. Fades that are already there are not changed.
- Where overlapping clips crossfade, **one waveform shows what is heard**. While a clip or one of its edges is dragged, the plain waveform is shown without fades.
- **Control + mouse wheel** zooms the time axis around the pointer, and the highest zoom is now 16 times higher.
- **Control + Shift + mouse wheel** changes the waveform height. It replaces ⌥⇧ + wheel.
- **Strip Silence…** in a clip's right-click menu now shows the result on screen while you move the sliders for threshold, minimum silence, fade time and fade curve. OK applies it.
- **Note**: MyDAW 5.6 and earlier do not read tempo and time signature changes during the song, and saving there loses them.

## Changes in 5.6

Released: 2026-12-30

- **MIDI files can be exported**, one for each instrument track (File → Export MIDI Files by Track). They are saved in the `midi` folder of the project folder.
- The piano roll's lower lane has a **Sustain** tab, and can show and edit other MIDI controls (CC) such as expression. Choose them with the three lines at the left end of the tabs. Controls found in the track get a tab marked ＊ by themselves.
- Added a **MIDI monitor**, a list of the MIDI messages coming from keyboards and other devices. Open it by clicking "MIDI:" in the status bar or from the Window menu.
- Piano roll: move notes with ← →, duplicate them with ⌘D, **Quantize Strength** and **Legato**.
- Added **Apply Sustain to Notes…** to a MIDI clip's right-click menu. It turns the effect of the sustain pedal into note lengths and deletes the sustain control.
- In the piano roll's velocity lane, drag a frame with the arrow tool to select the notes whose velocity dot is inside. Drag the dot of a selected note to change all the selected velocities in proportion. Use the pencil tool to set velocities by dragging.
- In the piano roll's pitch bend and CC graphs, drag a frame with the arrow tool to select dots, then move them together sideways (time) or up and down (value). ← → and Delete work on them too.
- The pitch bend and CC lanes show the graphs of the track's other clips in grey, and what a clip's trimmed edges hide as a faint dashed line (not editable there).

## Changes in 5.5

Released: 2026-12-29

- Added **autosave**. While a project is open, its project file is saved at a set interval in the `autosave` folder. The interval (1–60 minutes, 5 at first) and the number of files kept (5–99, 20 at first) can be changed in the settings. Nothing is saved during playback and recording; MyDAW saves after you stop. Your own project file does not change.
- When MyDAW did not quit normally, the next launch reports it and can **restore** the project from the last autosave, or open it as you last saved it.
- Opening a file in the `autosave` folder opens the original project as it was at that time, to go back to an earlier state.
- After MyDAW ended abnormally, the Mac's input and output devices and sample rate stayed changed. Launching MyDAW again and quitting it now puts them back.
- The settings window is now wide instead of tall, so that all of it fits on small screens.
- With an audio device that has more than 8 inputs, the input meters of tracks set to input 9 or higher did not move while armed for recording. They do now.
- When the audio device did not have the input a track was set to (a project made with a larger interface, for example), MyDAW recorded input 1 without saying so. Such an input is now shown in red with a warning mark, and recording does not start but tells you which tracks need another input. The setting is kept, so it works again with the original device.
- On an armed (R) track, the input and Mono/Stereo buttons are no longer tinted red, so that the red of an input the device does not have stands out.
- The manual (PDF) is now included in the app: **MyDAW Help** opens it without an internet connection.

## Changes in 5.4

Released: 2026-12-28

- A folder can be made a **group**, to record and edit tracks recorded with several microphones, such as drums, together. Turn on the folder's G button, and what you do to one of its audio tracks happens to all of them: making and recording takes, moving, splitting, fading and changing the volume of clips, range edits, and copying to the track. Volume, pan, M, S and effects stay per track. Tracks and takes in a group have a green square before their names.
- If the clips do not start and end together when a group is made, they are filled with silence to the same length (the original recordings are not changed).
- The right-click menus have “Duplicate Track Without Takes” and “Duplicate Folder Without Takes”. Tracks with takes cannot be made a group, so use such copies for that.
- The AI can turn groups on and off, duplicate without takes, and arm, comp and edit a whole group.
- Fixed: the AI could not move a track into the folder right above it.
- Fixed: audio files with another sample rate than the audio device could play up to one sample out of step with other tracks, depending on where playback started.
- Fixed: in a low mixer, the numbers of the fader scale overlapped.
- Fixed: saving within the first seconds after opening a project could replace the settings of effects and instruments with their defaults, and exporting then used the default settings.
- Fixed: saving a project that uses plug-ins not installed on this Mac lost those plug-ins' settings. They are now kept.
- Fixed: MyDAW could quit unexpectedly with a damaged project file, with extreme values sent by an AI, or when the AI chat's program ended at the wrong moment.
- Fixed: copying an extremely long range of a take to the track could freeze MyDAW and fill the disk. Ranges that do not fit in one audio file (4 GB) are now refused.
- When the disk fills up during a recording, MyDAW now stops recording and tells you. What was written stays on the track.
- Fixed: when recording was not possible (an audio device without an input, or no file could be made), MyDAW looked as if it was recording. It now tells you the reason.
- Fixed: quitting during playback or recording and choosing “Save” cancelled the quit without a word. MyDAW now stops, saves and quits.
- If MyDAW quits unexpectedly during a recording, nearly all of what was recorded until then is now kept in the file.
- Fixed: optimizing the recordings moved the original files to the Unused folder even when the project could not be saved.
- MyDAW now tells you when clips could not be reversed.

## Changes in 5.3

Released: 2026-12-28

- New built-in effect **MyExpander**: an expander that turns quiet sound down further, for use as a noise gate between phrases.
- New built-in effect **MyOverDrive**: distortion from hard to soft clipping, and a bit crusher. A picture of the wave shows how the sound is distorted.
- New built-in effect **MyAmbient**: adds the sound of a studio room to dry sources. There are four rooms (BOOTH, STUDIO, WOOD and STONE), with adjustable size and microphone distance.
- MyReverb shows the reverb you have set in pictures: a graph of the pre-delay and reverb time, the frequency range HPF and LPF leave, and the stereo width. You can also drag the pictures to change the settings.
- MyDelay has a graph of when, on which side and how loud the echoes come back.
- MyChannelStrip has phase invert for each channel, left/right swap, and WIDTH (0 % mono, 100 % unchanged, up to 200 %). Existing projects sound the same.
- Each mixer channel has a button that opens a large meter: the level coming into the channel and leaving it (PEAK / VU / RMS / loudness), and the spectrum.
- The horizontal scroll bars of the track view, the mixer and the piano roll now show the position and size of the part in view.
- The track view and the piano roll now have a vertical scroll bar at the right edge.
- The height of the piano roll's lower lane (velocity and so on) can be changed by dragging the empty space right of its tabs.
- Fixed: with the track height at its smallest, the rows of takes became too low to read their names.
- Click the time display in the transport bar to switch between beats and time (its separate button is gone).
- The right-click menu of an audio clip shows the clip's layer number before the file name.
- Fixed launching MyDAW or opening a project sometimes taking about two minutes before the window appeared.

## Changes in 5.2

Released: 2026-12-27

- Audio tracks now have **takes**: record several versions on one track and collect the best parts. Turn on TAKE in the track header and the takes appear below the track (it cannot be turned off again). A take's R chooses where to record, and its S lets you compare takes. Drag over the lower half of a take to select a range, then copy it to the track with “Copy to Track” in the right-click menu or the ↑ button. A copied clip shows the take it came from, such as “TAKE 01”.
- Dragging clips with ⇧ held moves them to another track or take without changing their time. Hold ⌥ as well to copy (MIDI clips too).
- The AI can work with takes too: list, add and delete them, set R and S, and copy a range to the track.
- Several volume automation dots can be selected and moved or deleted together. Click a dot to select it and ⇧-click to add more, drag a box around them from an empty part of the lane, or ⌘-drag to select a time range. Only dots of one track (or of MASTER) can be selected together. After selecting a time range with its dots, ⇧-click to take out or add single dots, or to deselect only the range. With both audio and dots selected, copy, cut, paste and delete take both. ⌘C and ⌘V copy the selected dots to the playhead, on another track or MASTER too.
- Fixed: duplicating a track or folder lost the curves of its volume automation line, leaving straight lines.
- Fixed: after a split MIDI clip was moved, the piano roll showed grey notes in the wrong place. It now shows the notes of the track’s other clips where they play, and the ranges without any clip are plain, without stripes.
- With “Follow the Track View” on in the piano roll, opening a MIDI clip now leaves it on and does not zoom.
- Fixed: in a narrow window, the chat button at the right end of the transport bar was hidden. When there is not enough room, the view scaling sliders now get shorter, and in a still narrower window some items are hidden.

## Changes in 5.1

Released: 2026-12-26

- The master mix can now be exported offline. The song is not played, so the export is silent and usually takes less time than the song lasts. Real-time export, as before, can still be chosen under “Rendering” in the export dialog (Offline is the default). Exports by the AI are offline too.
- While the AI exports the song, for example to measure levels, the playhead now moves and the view follows it with auto-scroll (also for exports from the File menu). Afterwards the playhead and the view return to where they were. Stopping playback or moving the playhead during an export now cancels it, instead of leaving a file that turns silent partway.
- You can change which of the overlapping clips is on top: right-click a clip and choose Bring This Clip to Top. A clip hidden completely underneath can be brought up from the same menu. When an edit makes clips newly overlap, a join without a fade automatically gets a 10 ms fade.
- Clips now show a small number at their top left for their layer order, counted through the whole track (1 is the bottom, and higher layers have higher numbers). The Bring Hidden Clip to Top list shows the same number, as “[number] file name”. MIDI clips have the numbers and the Bring to Top commands too.
- Added steps to chapter 18 of the operation manual for registering MyDAW with ChatGPT and other AI besides Claude.

## Changes in 5.0

Released: 2026-12-23

- New: a chat with Claude, the AI, built into MyDAW. Click the chat button at the right end of the transport bar (⇧⌘C) and ask in plain words, for example "Put test.wav on Audio 1 at bar 9" or "Set the tempo to 100", and Claude operates MyDAW. It uses Claude Code with your own Claude plan (Pro, Max, Team or Enterprise); MyDAW charges nothing. The chat can be shown over the window, as a panel at its right or as a separate window. Past conversations are kept, and the text size can be changed.
- New: external control. With **Accept commands from AI and other programs** turned on in Settings (off at first), Claude and other programs on this Mac can operate almost every MyDAW function: tracks, the mixer, audio and MIDI clips, notes, tempo and time signature, plug-ins and their settings, volume automation, export, and loudness measurement. An **AI** lamp in the transport bar lights while commands arrive. MyDAW shows no dialogs for these commands; Claude asks you in the chat before anything hard to undo. Clip, MIDI and automation edits can be undone with ⌘Z.
- Claude Code in Terminal or VS Code can also operate MyDAW: copy the registration command in Settings and run it once in Terminal.
- New: a chord track. **+** → **Add Chord Track** adds a row under the ruler for chord names (C, Am7 …), one per project, always in view while the tracks scroll. Double-click to write a one-bar chord; move and resize it like a clip. The AI can write chords too.
- The ruler's beat numbers (2, 3, 4 …) now sit right above their beat lines, so they stay in place when zoomed out; at a zoom of 25 or less they are left out.
- Volume automation lines (tracks and MASTER) can now be curved: hold ⌥ (Option) and drag the line between two dots up or down. Right-click a curved line and choose Straighten Curve to make it straight again. The AI can set curves too.
- Fixed ⌘C / ⌘V sometimes not working in the chat: ⌘C on a selected part of a message copied clips instead, and ⌘V after clicking low in the input box pasted clips. ⌘V while a message's text is selected now pastes into the input.
- The AI picks plug-in sounds faster: when a plug-in provides a description of its sounds in `~/Documents/MyDAW/AIGuides` (what each preset sounds like; for drums, which key plays what), the AI reads it with the preset list.
- Fixed: while recording, the waveform was drawn at the wrong width in projects not at 48 kHz (at 44.1 kHz it looked shortened). The recorded files were not affected.
- The operation manual has a new chapter 18, "Operating MyDAW with AI (Claude chat)", and a "Chord track" section in chapter 13.

## Changes in 4.1

Released: 2026-12-18

- MIDI clips can be made without recording: double-click an empty part of an instrument track to make an empty one-bar clip at that bar and open it in the piano roll. In the piano roll, double-clicking outside the clip (the shaded part) opens the clip there, or makes a new one.
- The operation manual has a new "Installing" section in chapter 2. It explains step by step how to allow the app on first launch (System Settings > Privacy & Security > Open Anyway).
- MyDAW > Check for Updates… looks for a newer version on GitHub. MyDAW also checks once a day at launch and, only when a new version is out, shows a notice on the main window while MyDAW is in front. The notice opens these release notes and the download page.

## Changes in 4.0

Released: 2026-11-10

**MIDI and instruments**
- Instrument tracks: choose an Audio Unit instrument and play it. Its settings are saved in the project.
- Play and record from a MIDI keyboard. Each armed instrument track records into a new MIDI clip, also together with audio tracks. A transport button switches between overdub and replace.
- Import Standard MIDI Files (File menu, or drop one on a lane).
- MIDI clip editing: select, move or copy (also to other instrument tracks), trim both edges, mute, duplicate, split, delete, cut / copy / paste and merge clips. Undo and redo cover all of it.
- Piano roll: double-click a MIDI clip to open it in the bottom panel. Pencil, eraser and arrow tools, a velocity lane and lanes for pitch bend, modulation and aftertouch.
- Quantize and adjustments in the piano roll for the selected notes: start / end quantize, length and velocity adjustment, transpose, octave shift and swing (random variation of velocity and start).
- Instruments with several outputs can give each output its own mixer channel; those channels can be hidden and shown.
- For drum instruments the piano roll can group its rows by drum instead of the keyboard (using a drum map).
- The status bar shows the MIDI devices being received, each with a light that shows while MIDI arrives.

**Mixer and editing**
- Buses, and an output destination menu under every fader.
- Volume automation: [A] in a track header or on MASTER shows a blue line; add dots to draw the level. It works as a gain apart from the fader and is included in exports. The MASTER automation lane folds with its triangle button.
- Time signatures: one per project, 1–16 over 4 or 8. The ruler, snap, metronome, MIDI recording, the piano roll and plug-ins follow it. Older projects open in 4/4.
- Keyboard shortcuts for the right-click commands: Cmd-T split at the playhead, Cmd-D duplicate to the playhead, Cmd-J merge MIDI clips, Cmd-M mute / unmute clips or notes. Cmd-M no longer minimizes the main window.
- Delete removes the selected clips or range.
- Clips are selected at mouse-down. Double-clicking a MIDI clip opens the piano roll only when the clip was already selected.
- Tracks can shrink to 28 pt, half the old minimum. Double-click the track height slider to return to the smallest height that still shows the buttons.
- "Add Track" in the track menus is now "Add Audio Track".
- While P (punch) is on, the export range starts with the punch range.

**Effects**
- MyMaximizer has two modes. MODERN (new inserts) is louder at the same settings and distorts low notes less; CHAR sets the speed of its limiter. CLASSIC is the previous sound, and projects saved before open in it.
- Audio Unit plug-ins receive the song position in samples. While stopped they receive the playhead position instead of 0.

**Display and response**
- The waveform drawn while recording is more accurate.
- Clicks on track headers and mixer channels react faster in large projects (about 500 ms to about 100 ms on a 23-track, 181-clip song).
- The recordings folder path and link are removed from the status bar.

**Fixes**
- Selecting some instruments crashed MyDAW. The screen now pauses briefly while a plug-in loads.
- Several crashes found in a review of the code are fixed (engine start, restoring plug-in state, typed numbers, project files, damaged audio files and more).
- Clicking the ruler during playback with an armed track no longer starts recording.
- The pointer over clip edges changes more reliably.

## Changes in 3.1

Released: 2026-10-11

- Tuner (MyTuner), opened with the tuning-fork button in the transport bar.
- De-esser (MyDeEsser).
- Plug-in windows and the tuner stay on screen while another app is in front (behind that app, in front of MyDAW's main window).
- Tempo sync (SYNC) for MyDelay and MyChorusPan: they follow the project BPM, and Auto Pan locks to the bars. Audio Unit plug-ins receive the tempo, time signature, song position and transport state.
- MyReverb's sound is tuned to keep its presence at low reverb levels.
- The sample rate is saved per project. Changing the audio devices or the sample rate restarts MyDAW.
- Armed tracks: the track gets a light red background, R is lit and blinks while recording. With punch on, P and the punch range blink while waiting and stay lit while recording inside the range.
- Square LFO edges in MyChorusPan no longer pop.

## Changes in 3.0

Released: 2026-10-09

- Built-in effects MyReverb, MyDelay, MyChannelStrip and MyMaximizer.
- Dragging a plug-in to another channel's insert list inserts a copy with the same settings.
- The main window and plug-in windows act on the first click even when another window or app is in front. Space, R and ← work while a plug-in window is active.
- New effect MyChorusPan (chorus, flanger, auto pan).
- WIDTH control for MyReverb.
- A plug-in that is switched off is taken out of the signal path by MyDAW, because some plug-ins turned stereo into mono in their own bypass.
- MyMaximizer: the history graph shows 0 to −24 dB in finer detail; UPWARD threshold −6 dBFS, amount 0 to +9 dB.
- Cancel in the master export dialog could crash; fixed.
- Restoring plug-in state and reconnecting input monitoring are more robust.

## Earlier versions (main features added)

- **2.3** (2026-10-07): Duplicate tracks and folders (with clips, mixer settings, sends and plug-ins). Operate several channels together with Shift / Cmd-click. Unavailable plug-ins shown in red. Optimize recordings to minimum size for sharing.
- **2.2** (2026-10-06): Master export dialog; export as WAV (16 / 24-bit) or MP3.
- **2.1** (2026-10-04): Track folders. Rollback recording (playback starts some bars before the playhead). Waveforms drawn from the samples when zoomed in all the way. Folder dividers and colours in the mixer.
- **2.0** (2026-10-03): A project is a `.mydaw` file saved anywhere, with its recordings in a `Recordings` folder next to it. Strip silence for clips.
- **1.9** (2026-10-01): Reorder tracks by dragging the track header. Metronome on / off while playing or recording.
- **1.8** (2026-09-30): Mono / stereo switch on recorded tracks. Right-click commands on several clips. Auto-scroll during playback. Mute and solo for FX channels. Automatic plug-in delay compensation. Song start and end flags. Tidying up unused recordings. The operation manual from the Help menu.
- **1.7** (2026-09-30): Fades with adjustable curves, normalize, reverse. Multiple clip selection, range selection, cut / copy / paste. Waveforms drawn at the level heard, with zoom. Japanese and English screens. Separate input and output devices. Import of WAV files at other sample rates.
- **1.5** (2026-09-28): VST3 plug-in support.
- **Before 1.5** (from 2026-09-22): recording (input per track, 24-bit WAV), punch in / out, input monitoring, clip editing (move, trim, gain, fades, split, duplicate, mute, undo), crossfades between overlapping clips, mixer (inserts, sends, faders, meters, pan, mute / solo), Audio Unit effects, FX channels, BPM and ruler, metronome, master export, project save / load, WAV import, track colours.
