import Foundation

// MARK: - project.* (stage 1: state only)

@MainActor
enum ProjectCommands {
    static var all: [ControlCommand] {
        [
            ControlCommand(
                "project.get_state",
                "The whole project in brief: tempo, meter, song range, tracks (number, name, kind, level, pan, M/S, inserts, sends, content range), FX channels, MASTER, transport. detail \"full\" adds clips and plug-in slots. Notes are read with midi.get_notes.",
                properties: ["detail": ControlSchema.string("summary (default) or full.", enum: ["summary", "full"])],
                attributes: [.core]
            ) { context in
                let detail = try context.params.string("detail") ?? "summary"
                guard detail == "summary" || detail == "full" else {
                    throw ControlError.invalid("detail", "\"summary\" or \"full\"")
                }
                return StateSerializer.state(context.state, full: detail == "full")
            },
            ControlCommand(
                "project.save",
                "Saves the open project to its file (as File > Save). Only while stopped; a project never saved yet cannot be saved this way (the user saves it once in MyDAW).",
                attributes: [.needsProject, .stoppedOnly, .core]
            ) { context in
                let state = context.state
                guard let url = state.currentProjectURL else {
                    throw ControlError(.invalidParams, "This project has no file yet.", hint: "Ask the user to save it once in MyDAW (File > Save).")
                }
                var failure: String?
                guard state.saveProject(onError: { failure = $0 }) else {
                    throw ControlError(.internalError, failure ?? "The project could not be saved.")
                }
                return ["saved": url.path]
            },
            ControlCommand(
                "selection.get",
                "What the user has selected on screen (read only; commands never change it): current track, selected audio and MIDI clips, the time range (with its take number when it lies in a take), and the clip open in the piano roll with its selected notes.",
                attributes: [.needsProject]
            ) { context in
                let state = context.state
                var result: [String: Any] = [:]
                if let id = state.selectedTrackId, let track = state.tracks.first(where: { $0.id == id }) {
                    let owner = state.parentTrack(ofTake: track) ?? track
                    var entry: [String: Any] = ["name": owner.name, "id": owner.id.uuidString]
                    if track.kind == .take { entry["take"] = track.takeNumber }
                    result["track"] = entry
                }
                result["clips"] = state.tracks.flatMap { track in
                    track.clips.filter { track.selectedClipIDs.contains($0.id) }.map { ClipCommands.clipJSON($0, on: track, in: state) }
                }
                result["midiClips"] = state.tracks.flatMap { track in
                    track.midiClips.filter { track.selectedMIDIClipIDs.contains($0.id) }.map { MIDICommands.clipJSON($0, on: track, in: state) }
                }
                if let range = state.timeSelection {
                    var entry: [String: Any] = [
                        "start": ControlUnits.positionJSON(seconds: range.start, in: state),
                        "end": ControlUnits.positionJSON(seconds: range.end, in: state),
                        "tracks": state.tracks.filter { range.trackIDs.contains($0.id) }
                            .map { (state.parentTrack(ofTake: $0) ?? $0).name },
                    ]
                    // A range in a take lies in that take alone.
                    if let take = state.tracks.first(where: { range.trackIDs.contains($0.id) && $0.kind == .take }) {
                        entry["take"] = take.takeNumber
                    }
                    result["timeRange"] = entry
                }
                if state.bottomPanel == .pianoRoll, let track = state.pianoRoll.track, let clip = state.pianoRoll.clip {
                    result["pianoRoll"] = [
                        "clip": MIDICommands.clipJSON(clip, on: track, in: state),
                        "selectedNotes": MIDICommands.notesJSON(clip, in: state, indices: state.pianoRoll.validSelection(in: clip)),
                    ]
                }
                return result
            },
        ]
    }
}

// MARK: - transport.*

@MainActor
enum TransportCommands {
    /// Stops playback at `transport.play`'s `until`.
    private static var stopWatch: Task<Void, Never>?

    static var all: [ControlCommand] {
        [
            ControlCommand(
                "transport.get",
                "Whether MyDAW is playing or recording, and the playhead position.",
                attributes: [.core]
            ) { context in
                StateSerializer.transport(context.state)
            },
            ControlCommand(
                "transport.play",
                "Starts playback (not recording). 'from' moves the playhead first; 'until' stops playback when the playhead reaches it. Playing already: only 'from' and 'until' apply.",
                properties: ["from": ControlSchema.position, "until": ControlSchema.position],
                attributes: [.needsProject, .core]
            ) { context in
                let state = context.state
                let engine = state.audioEngine
                let from = try ControlUnits.position(context.params, "from", in: state)
                let until = try ControlUnits.position(context.params, "until", in: state)
                if let from, let until, until <= from {
                    throw ControlError.invalid("until", "after 'from'")
                }
                if engine.isRecording || engine.isRecordPass {
                    throw ControlError(.recording, "MyDAW is recording.", hint: "Stop first (transport.stop).")
                }
                stopWatch?.cancel()
                stopWatch = nil

                let isRunning = engine.isPlaying || engine.isStartingPlayback
                if let from {
                    if isRunning {
                        engine.seek(to: from, tracks: state.tracks, fxChannels: state.fxChannels)
                    } else {
                        engine.rewind(tracks: state.tracks, to: from)
                    }
                }
                state.revealPlayhead(at: from ?? engine.currentTime)
                if !isRunning {
                    state.toggleTransport(recordArmedTracks: false)
                    let started = await ControlCommands.wait(timeout: 5) {
                        engine.isPlaying || !engine.isStartingPlayback
                    }
                    if !started || !engine.isPlaying {
                        throw ControlError(.internalError, "Playback did not start.")
                    }
                }
                if let until {
                    watchStop(at: until, state: state)
                }
                return StateSerializer.transport(state)
            },
            ControlCommand(
                "transport.stop",
                "Stops playback or recording. Recorded takes are kept, as with the stop button.",
                attributes: [.needsProject, .core]
            ) { context in
                let state = context.state
                let engine = state.audioEngine
                stopWatch?.cancel()
                stopWatch = nil
                if engine.isPlaying || engine.isRecording || engine.isStartingPlayback {
                    state.toggleTransport(recordArmedTracks: false)
                    _ = await ControlCommands.wait(timeout: 5) {
                        !engine.isPlaying && !engine.isRecording && !engine.isStartingPlayback
                    }
                }
                return StateSerializer.transport(state)
            },
            ControlCommand(
                "transport.locate",
                "Moves the playhead. 'to' is a position, or \"song_start\" / \"start\" (the very start). Playback goes on from there if running.",
                properties: ["to": [
                    "description": "Position, \"song_start\" (the start flag, or the start without one) or \"start\".",
                    "anyOf": [["type": "string"], ["type": "number"], ["type": "object"]],
                ] as [String: Any]],
                required: ["to"],
                attributes: [.needsProject, .core]
            ) { context in
                let state = context.state
                let engine = state.audioEngine
                if engine.isRecording || engine.isRecordPass {
                    throw ControlError(.recording, "MyDAW is recording.", hint: "Stop first (transport.stop).")
                }
                let target: Double
                switch context.params.raw("to") as? String {
                case "start": target = 0
                case "song_start": target = state.songStartTime ?? 0
                default: target = try ControlUnits.position(context.params, "to", in: state) ?? 0
                }
                if engine.isPlaying || engine.isStartingPlayback {
                    engine.seek(to: target, tracks: state.tracks, fxChannels: state.fxChannels)
                } else {
                    engine.rewind(tracks: state.tracks, to: target)
                }
                state.revealPlayhead(at: target)
                return StateSerializer.transport(state)
            },
        ]
    }

    private static func watchStop(at time: Double, state: ProjectState) {
        stopWatch = Task { @MainActor in
            let engine = state.audioEngine
            while !Task.isCancelled {
                guard engine.isPlaying, !engine.isRecording else { return }
                if engine.currentTime >= time {
                    state.toggleTransport(recordArmedTracks: false)
                    return
                }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
        }
    }
}
