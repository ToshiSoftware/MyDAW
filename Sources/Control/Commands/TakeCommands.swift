import Foundation

/// The takes of an audio track (docs/TAKES_PLAN_en.md, docs/AI_CONTROL_PLAN_en.md
/// §5.16). A take is given as "track" and "take", its number. Copying to the
/// track is one Undo step; the rest is not in Undo, as in the UI. In a group
/// folder every command works on all its audio tracks, as in the UI.
@MainActor
enum TakeCommands {
    private static let takeSchema = ControlSchema.integer("Take number, as shown in its header (1 = TAKE 01).")
    private static let trackAndTake: [String: Any] = ["track": ControlSchema.track, "take": takeSchema]
    private static let takeAndValue: [String: Any] = [
        "track": ControlSchema.track, "take": takeSchema,
        "value": ControlSchema.boolean("On (true) or off (false)."),
    ]

    private static func takeJSON(_ take: AudioTrack, in state: ProjectState) -> [String: Any] {
        [
            "take": take.takeNumber,
            "recordArmed": take.isRecordArmed,
            "solo": take.isSoloed,
            "clips": take.clips.map { ClipCommands.clipJSON($0, on: take, in: state) },
        ]
    }

    private static func takesJSON(of track: AudioTrack, in state: ProjectState) -> [String: Any] {
        [
            "track": track.name,
            "trackID": track.id.uuidString,
            "takeMode": track.hasTakes,
            "shown": track.areTakesShown,
            "takes": state.takes(of: track).map { takeJSON($0, in: state) },
        ]
    }

    /// The take, and under "group" the ones with its number on the other
    /// tracks of its group folder, changed with it.
    private static func groupJSON(_ take: AudioTrack, in state: ProjectState) -> [String: Any] {
        var entry = takeJSON(take, in: state)
        let others = otherTracks(of: take, in: state)
        if !others.isEmpty { entry["group"] = others }
        return entry
    }

    /// The names of the group's other tracks; empty outside a group.
    private static func otherTracks(of row: AudioTrack, in state: ProjectState) -> [String] {
        state.groupLanes(of: row).filter { $0 !== row }.map { (state.parentTrack(ofTake: $0) ?? $0).name }
    }

    /// Takes come and go only while stopped, and not while a recording is
    /// being finished.
    private static func canChangeTakes(_ state: ProjectState) throws {
        guard state.canChangeTakes else {
            throw ControlError(.recording, "Takes cannot be changed until the recording is finished.", hint: "Wait a moment and try again.")
        }
    }

    static var all: [ControlCommand] {
        [
            ControlCommand(
                "take.list",
                "The takes of an audio track (or of every track in take mode) with number, R, S and clips.",
                properties: ["track": ControlSchema.track],
                attributes: [.needsProject]
            ) { context in
                let state = context.state
                let tracks = try context.params.raw("track").map { [try ClipCommands.audioTrack($0, in: state, field: "track")] }
                    ?? state.tracks.filter(\.hasTakes)
                return ["tracks": tracks.map { takesJSON(of: $0, in: state) }]
            },
            ControlCommand(
                "take.enable",
                "Turns an audio track's take mode on: it gets takes 1 and 2, its clips move to take 1 and the track becomes empty. In a group folder, on all its audio tracks. Cannot be turned off again.",
                properties: ["track": ControlSchema.track],
                required: ["track"],
                attributes: [.needsProject, .mutating, .stoppedOnly, .destructive],
                confirmation: { context in
                    guard let track = try? ControlReferences.track(context.params, in: context.state) else {
                        return "Take mode cannot be turned off again."
                    }
                    // Nothing to lose: the handler answers.
                    if track.kind != .audio || track.hasTakes { return nil }
                    if let folder = context.state.groupFolder(of: track) {
                        return "Take mode is turned on for every audio track of the group folder \"\(folder.name)\" and cannot be turned off again. Their clips move to take 1, and MyDAW's Undo history is cleared."
                    }
                    return "Take mode of \"\(track.name)\" cannot be turned off again. Its clips move to take 1, and MyDAW's Undo history is cleared."
                }
            ) { context in
                let state = context.state
                let track = try ClipCommands.audioTrack(context.params.raw("track")!, in: state, field: "track")
                guard !track.hasTakes else {
                    throw ControlError(.invalidParams, "Track \"\(track.name)\" is already in take mode.", field: "track")
                }
                try canChangeTakes(state)
                let current = state.selectedTrackId
                state.turnOnTakeMode(for: track)
                state.selectedTrackId = current
                var result = takesJSON(of: track, in: state)
                let others = otherTracks(of: track, in: state)
                if !others.isEmpty { result["group"] = others }
                return result
            },
            ControlCommand(
                "take.add",
                "Adds an empty take to a track in take mode (the next number, at most 99), in a group folder to every audio track. Returns it.",
                properties: ["track": ControlSchema.track],
                required: ["track"],
                attributes: [.needsProject, .mutating, .stoppedOnly]
            ) { context in
                let state = context.state
                let track = try ClipCommands.audioTrack(context.params.raw("track")!, in: state, field: "track")
                guard track.hasTakes else {
                    throw ControlError(.invalidParams, "Track \"\(track.name)\" is not in take mode.", field: "track", hint: "take.enable turns it on.")
                }
                try canChangeTakes(state)
                let before = Set(state.takes(of: track).map(\.id))
                state.addTake(to: track)
                guard let take = state.takes(of: track).first(where: { !before.contains($0.id) }) else {
                    throw ControlError(.invalidParams, "The track already has \(ProjectState.maximumTakeNumber) takes.", field: "track")
                }
                return groupJSON(take, in: state)
            },
            ControlCommand(
                "take.delete",
                "Deletes a take with its clips (the last take stays; the others keep their numbers), in a group folder the one with this number on every track.",
                properties: trackAndTake,
                required: ["track", "take"],
                attributes: [.needsProject, .mutating, .stoppedOnly, .destructive],
                confirmation: { context in
                    let take = try? ControlReferences.take(context.params, in: context.state)
                    if let take, let folder = context.state.groupFolder(of: take) {
                        return "Deleting take \(take.takeNumber) removes it and its clips from every track of the group folder \"\(folder.name)\". This cannot be undone."
                    }
                    let name = take.map { context.state.recordingName(for: $0) } ?? "the take"
                    return "Deleting \"\(name)\" removes the take and its clips. This cannot be undone."
                }
            ) { context in
                let state = context.state
                let take = try ControlReferences.take(context.params, in: state)
                try canChangeTakes(state)
                guard let parent = state.parentTrack(ofTake: take), state.canDeleteTake(take) else {
                    throw ControlError(.invalidParams, "The last take of a track cannot be deleted.", field: "take")
                }
                let number = take.takeNumber
                let others = otherTracks(of: take, in: state)
                state.deleteTake(take)
                var result: [String: Any] = ["deleted": number, "track": parent.name, "takes": state.takes(of: parent).map(\.takeNumber)]
                if !others.isEmpty { result["group"] = others }
                return result
            },
            ControlCommand(
                "take.set_record_arm",
                "Turns a take's R on or off. One take per track: turning one on turns the others off. Recording on the track goes to that take. In a group folder the take with this number on every track follows. Not while recording.",
                properties: takeAndValue,
                required: ["track", "take", "value"],
                attributes: [.needsProject]
            ) { context in
                let state = context.state
                let take = try ControlReferences.take(context.params, in: state)
                if state.audioEngine.isRecordingLocked { throw ControlError(.recording, "Not while recording.") }
                if take.isRecordArmed != (try TrackCommands.requiredBool(context.params, "value")) {
                    state.toggleRecordArm(forTake: take)
                }
                return groupJSON(take, in: state)
            },
            ControlCommand(
                "take.set_solo",
                "Turns a take's S on or off. One take per track: it plays instead of the track's own clips, through the track's plug-ins and fader, and is what an export contains. Works during playback. The takes are shown if they were hidden (hiding them turns S off). In a group folder the take with this number on every track follows. Not saved with the project.",
                properties: takeAndValue,
                required: ["track", "take", "value"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                let take = try ControlReferences.take(context.params, in: state)
                let value = try TrackCommands.requiredBool(context.params, "value")
                if take.isSoloed != value {
                    if value, let parent = state.parentTrack(ofTake: take) {
                        guard state.isTrackVisible(parent) else {
                            throw ControlError(.invalidParams, "Track \"\(parent.name)\" is hidden in a closed folder, where a take cannot be soloed.",
                                               field: "track", hint: "Open the folder with folder.set.")
                        }
                        if !parent.areTakesShown { state.toggleTakesShown(of: parent) }
                    }
                    state.toggleSolo(forTake: take)
                }
                return groupJSON(take, in: state)
            },
            ControlCommand(
                "take.copy_to_track",
                "Copies a time range of a take to its track, at the same time, on top of the clips there. The take's clips are copied as they are, cut to the range. Only clips are copied: where the range has none, older clips of the track are still heard (clear them first if they should not be). They are independent of the take. One Undo step. Returns the first new clip, and all of them in 'clips' (bottom to top) when there are several. It is heard once no take of the track is soloed. In a group folder the take with this number on every track is copied to its own track (nothing where it has no clip): send it for one track only.",
                properties: [
                    "track": ControlSchema.track, "take": takeSchema,
                    "start": ControlSchema.position, "end": ControlSchema.position,
                ],
                required: ["track", "take", "start", "end"],
                attributes: [.needsProject, .mutating, .longRunning]
            ) { context in
                let state = context.state
                try ClipCommands.notRecording(state)
                let take = try ControlReferences.take(context.params, in: state)
                guard let start = try ControlUnits.position(context.params, "start", in: state) else { throw ControlError.missing("start") }
                guard let end = try ControlUnits.position(context.params, "end", in: state) else { throw ControlError.missing("end") }
                guard end - start >= AudioClip.minimumDuration else { throw ControlError.invalid("end", "at least 0.1 ms after 'start'") }
                guard state.groupLanes(of: take).contains(where: { ProjectState.hasSound(in: $0, from: start, to: end) }) else {
                    throw ControlError(.invalidParams, "Take \(take.takeNumber) has no unmuted clip in this range.", hint: "take.list shows its clips.")
                }
                let clips: [AudioClip]
                do {
                    clips = try state.copyToTrack(from: take, start: start, end: end)
                } catch {
                    throw ControlError(.internalError, "The range could not be copied: \(error.localizedDescription)")
                }
                guard let parent = state.parentTrack(ofTake: take) else {
                    throw ControlError(.internalError, "The take has no track.")
                }
                // Only other takes of the group have clips there.
                guard let clip = clips.first else { return ["clips": []] }
                var result = ClipCommands.groupJSON(state.groupClips(of: clip, on: parent), in: state)
                if clips.count > 1 { result["clips"] = clips.map { ClipCommands.clipJSON($0, on: parent, in: state) } }
                return result
            },
        ]
    }
}
