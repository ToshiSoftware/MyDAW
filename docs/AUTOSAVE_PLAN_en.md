# Autosave and crash recovery: development plan

Written: 2026-12-29. Target version: V5.5. Status: approved 2026-12-29, all stages implemented

Saves the open project automatically at a set interval. If MyDAW did not quit normally, the next launch reports what happened and restores the project from the newest autosave.

## 1. Specification

★ marks what this design adds to the original request.

### 1.1 Autosave

- Only the project file is saved, into an `autosave` folder in the project folder. The folder is made at the first autosave. Recordings are not copied.
- File name: `autosave_[project name]_[YYYY_MM_DD_HH_MM_SS].mydaw` (the Mac's local time).
- The project file itself is never written to, and autosaves do not appear in Recent Projects.
- ★ Nothing is saved when the content has not changed since the last save (automatic or manual). Otherwise identical files would push out the older history while MyDAW is left open. Differences only in playhead, scroll, zoom or selection do not count as changes.
- Past the file limit, the oldest files are deleted, after the new one has been written.
- ★ Files are counted per project name, so projects sharing a folder never delete each other's autosaves. Only files whose name matches the format exactly are deleted.
- Autosaves stay after a manual save and after quitting.

### 1.2 When it saves

| State | Action |
|---|---|
| Stopped | saves |
| Playing, recording, or finishing a recording | does not save; if a save came due meanwhile, it is made as soon as the transport has stopped and the recording is finished |
| Exporting, optimizing recordings, in the middle of an edit such as a drag, a dialog on screen | waits, then saves at once |
| No project open, MyDAW restarting | does not save |

- During a save, playback and recording cannot start and nothing that affects the project can be edited (AI commands included). Keys and clicks made meanwhile take effect after the save.
- Mixing without ever stopping playback is not autosaved until the stop. An abnormal end during that time goes back to the last save before playback started.
- A successful autosave shows nothing. A failure (disk full, not writable) is reported once in a short message that does not interrupt work, and tried again at the next interval.

### 1.3 Settings

The settings window gets an Autosave section. The settings are for MyDAW as a whole, not per project.

| Item | Range | Default |
|---|---|---|
| Interval | 1–60 minutes | 5 minutes |
| Number of files | 5–99 | 20 |

- A value out of range becomes the nearest limit.
- The interval takes effect on Apply. After the number is lowered, the extra files are deleted at the next autosave.

### 1.4 Report and recovery

An "abnormal end" is any end of MyDAW, with a project open, that did not go through the normal quit: a crash, but also a forced quit, a power failure or a forced restart of the Mac.

The next launch shows:

- the project's name and location
- what MyDAW was doing (recording, playing, opening the project and so on)
- the times of the last autosave and the last manual save
- the names of recordings made after the autosave that no clip uses
- a button showing the macOS crash report in the Finder, if there is one

| Button | Action |
|---|---|
| Restore: Open Last Autosave (default) | opens the newest autosave's content as the original project |
| Open Last Manual Save | opens the project as last saved by hand |
| Don't Open | goes to the start screen |

- Restoring leaves the project file unchanged. It is overwritten only when the user saves.
- ★ If the manual save is newer than the autosave, or there is no autosave yet, Open Last Manual Save is the default: restoring would go back to older content.
- ★ If MyDAW ends abnormally again while restoring, the report says so and Don't Open is the default, so that a faulty plug-in does not cause an endless loop.
- ★ If an autosave cannot be read, the next newest is used and its time is shown.

### 1.5 Opening an autosave by hand ★

- Opening an autosave with Open Project or from the Finder works like a recovery: its content opens as the original project. This is the way back to a point before the newest autosave.
- MyDAW asks first: "[project name] will be opened as autosaved at [time]. The project file does not change until you save."
- Without this handling, the `autosave` folder would be taken for the project folder and no recording would be found.

### 1.6 What cannot be recovered

- Edits made after the last autosave.
- The clip of a take being recorded when MyDAW ended. Its WAV file stays in `Recordings` (since 5.4; up to about the last 5 seconds may be lost). The report names it, and it can be imported by hand.
- The Undo history.

## 2. Design

### 2.1 Autosave

1. **Separate document building**: the part of `ProjectState.saveProject` that builds the `ProjectDocument` becomes `makeProjectDocument()`, shared by manual and automatic saves, so that a new saved item cannot be missing from one of them.
2. **`AutosaveController` (new, `Sources/Models/Autosave.swift`)**: checks every second whether a save is due and 1.2 allows it. If not allowed, the save stays due and is checked again a second later.
3. **No operations during a save**: building the document, writing it and deleting old files run on the main thread without a break. Starting playback or recording, editing and AI commands all run on that thread, so none can come in between. Adding a check to each operation instead would be easy to get incomplete. Manual saves already work this way, and the files are small (7). Writes are `.atomic`, so an interrupted one leaves no broken file.
4. **Detecting changes**: MyDAW has no "unsaved changes" flag. The document without view items such as the playhead is encoded to JSON and compared with that of the last save. A plug-in that returns different data on every read causes a save each time, which is harmless.
5. **Link to the original**: only autosaved documents hold `autosaveOf` (the original file name). Older versions ignore unknown items, so the format stays at version 8.
6. **Long names**: the project name part is shortened to stay within the 255-byte limit of a file name. `autosaveOf` keeps the full name.
7. **Size**: the 25 projects checked are at most 0.4 MB each: about 8 MB for 20 files, 40 MB for 99.

### 2.2 Detecting an abnormal end

- **Marker file**: while a project is open, `~/Library/Application Support/MyDAW/Sessions/<process ID>.json` exists. It holds the process start time, the project's location, the state, the last autosave and manual save, and the source of a recovery. It is rewritten when any of these changes.
- **Decision**: a marker found at launch whose process no longer runs means an abnormal end. Process IDs are reused, so the start time is compared too.
- **Removal**: as soon as the quit is decided, before plug-ins are released (the start of `applicationWillTerminate`), and in `relaunch` once saving is settled. A plug-in crash during shutdown is not reported, since the user has already decided about saving.
- **Restarts**: when MyDAW restarts itself, for a sample-rate change for example, the old and new copies run together briefly. With one marker per process they do not overwrite each other's.
- **Marked before opening**: `loadProject` first writes "opening". This catches a crash while opening, and repeated failed recoveries.

### 2.3 Recovery

- `loadProject(from:projectFolderURL:)` also takes the original project's URL, separate from the file it reads. The original is used for `currentProjectURL`, the project folder and Recent Projects.
- A recording missing from `Recordings` is looked up by name in `Recordings/Unused`, in case unused recordings were moved or optimized after the autosave.
- A project at another sample rate is opened by restarting MyDAW, here with `--recover <autosave path>`. At present the first argument ending in `.mydaw` is opened, in two places (`ProjectState.launchArguments` and `MainDAWView.onAppear`); reading the arguments moves to one place.
- The report is a sheet on the main window: a `runModal` at launch once stayed hidden and blocked quitting. It appears after the startup log closes, and the update notice comes after it.
- When MyDAW is launched by opening a file in the Finder, the report comes first and the file opens after the answer.

### 2.4 Checked: not affected

- Moving unused recordings and optimizing only look at `.mydaw` files directly in the project folder, not in `autosave`. Recordings used only by autosaves are moved as unused, but can still be restored (2.3).

### 2.5 Putting the audio device settings back

- While it runs, MyDAW changes the Mac's default input and output devices and the sample rate, and puts them back at quit. After an abnormal end they stayed changed, and the next MyDAW took them for the original settings.
- Just before a change, the original and the changed values are written to `~/Library/Application Support/MyDAW/AudioDevices/<process ID>.json`, which is deleted once they are back (`Sources/Audio/DeviceSettingsRecord.swift`). It is separate from the marker in 2.2 because the settings change without a project too.
- Devices are recorded by UID; their IDs change when reconnected.
- The next launch takes over the original values from a record left behind and puts them back when that MyDAW quits. Until then they stay changed.
- A value that is no longer what MyDAW set was changed by the user and stays. It also stays when the original device is not connected.

## 3. Stages

| Stage | Content | To check |
|---|---|---|
| 1 | separate document building, autosave, settings | names, interval, file limit, no changes; no save while playing or recording, but one after the stop; time taken (no noticeable pause) |
| 2 | opening an autosave | recordings are found, saving goes to the original file, projects at another sample rate |
| 3 | detection, report, recovery | forced quits while stopped, playing, recording and opening; no report after a normal quit or restart |
| 4 | strings in both languages, manual, release notes, analysis documents | text matches the screens |

- If stage 1 shows slow saves (a slow disk, plug-ins with large states), an "Autosaving" message is added.
- The Windows version follows once the Mac version is settled, with the same folder, file names and `autosaveOf`.

## 4. Decisions (approved by the user 2026-12-29)

1. **Skip the save when nothing changed** (1.1).
2. **Default to the saved project when the manual save is newer** (1.4).

4. **Carry over audio device settings left changed by an abnormal end, and put them back** (2.5, added 2026-12-29).

Not included, can be added on request:

- Placing a take that was being recorded at the abnormal end back on its track and position.

## 5. Progress

- 2026-12-29: proposal written.
- 2026-12-29: at the user's request, no saves while playing or recording (made after the stop instead), and no playback, recording or editing during a save.
- 2026-12-29: approved by the user. Stage 1 implemented (build 5.4.20261229.1000). File names, limit, protection of other projects and long names tested. Checked in the running app: no save during playback, a save within 1 second after the stop, no save when nothing changed, waiting while a dialog is open. Recording not checked yet. The settings window is now about 1070 pt high.
- 2026-12-29: stage 2 implemented (build 5.4.20261229.1022). `AutosaveFiles.source(of:)` gives the original project and the time. Arguments are read in `launchArguments` only, with the new `--recover`.
- 2026-12-29: stage 2 checked in the running app (copy of a song, 41 clips, 13 plug-ins): restart for another sample rate, a recording in Unused, the project file unchanged, and saving to it all work. A save takes about 0.01 s.
- 2026-12-29: at the user's request the settings window has two columns like the Windows version (left: environment, audio, compensation; right: autosave, other, external control). Stage 3 implemented (build 5.4.20261229.1031, `Sources/Models/SessionRecord.swift`). The marker does not hold the times of the last autosave and manual save; they are read from the files at launch. Only autosaves made in that session, or the one it was opened with, are restored (earlier ones belong to work the user saved or dropped). "Opening" lasts until 5 seconds after the plug-ins have loaded. Quitting without an answer brings the report back at the next launch. The decisions are unit-tested.
- 2026-12-29: stage 3 checked in the running app: forced quits while stopped, playing and restoring, a normal quit, and quitting without an answer all work. Fixed: MyDAW could not quit while the report was shown (build 5.4.20261229.1053). The settings window is 889×656 pt. Not checked: a forced quit while recording, the crash report button. After a forced quit the Mac's default devices and sample rate stay changed (handled in the next entry).
- 2026-12-29: 2.5 implemented at the user's request (build 5.4.20261229.1102). Unit-tested and checked with real devices: the default input and output and the sample rate (44.1 to 48 kHz) come back, and a device the user has changed stays.
- 2026-12-29: at the user's request the report's buttons are now "Restore: Open Last Autosave" and "Open Last Manual Save".
- 2026-12-29: the user checked the settings window, autosave around recording, a forced quit while recording, and opening an autosave with Open Project. Stage 4 (manual, release notes, analysis, specification) done.
