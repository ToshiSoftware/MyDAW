import Foundation

/// Audio clips, time ranges and Undo (docs/AI_CONTROL_PLAN_en.md §5.5,
/// §5.11). Every clip edit is one step in MyDAW's Undo, as in the UI; none
/// changes the user's selection. A clip or track in a group folder is edited
/// together with those that go with it, as in the UI.
@MainActor
enum ClipCommands {
    static var all: [ControlCommand] {
        clipCommands + rangeCommands + undoCommands
    }

    static let takeSchema = ControlSchema.integer("Take number, with 'track': the clip number is then in that take. (A clip ID finds clips in takes by itself.)")

    static let clipSchema: [String: Any] = [
        "description": "Clip ID (from clip.list), or its number on 'track' (from 1, as clip.list gives it).",
        "anyOf": [["type": "string"], ["type": "integer"]],
    ]

    // MARK: References

    /// The clip named by `key`: an ID anywhere, or a number on `track`.
    static func clip(_ params: ControlParams, _ key: String = "clip", in state: ProjectState) throws -> (track: AudioTrack, clip: AudioClip) {
        guard let value = params.raw(key) else { throw ControlError.missing(key) }
        if let text = value as? String, let id = UUID(uuidString: text) {
            for track in state.tracks {
                if let clip = track.clips.first(where: { $0.id == id }) { return (track, clip) }
            }
            throw ControlError(.notFound, "No audio clip has ID \(text).", field: key, hint: "List clips with clip.list.")
        }
        let number: Int
        if let n = value as? NSNumber, !ControlParams.isBool(n), n.doubleValue.rounded() == n.doubleValue {
            number = n.intValue
        } else if let text = value as? String, let n = Int(text) {
            number = n
        } else {
            throw ControlError.invalid(key, "a clip ID or a clip number with 'track'")
        }
        guard params.has("track") else {
            throw ControlError.invalid(key, "a clip ID, or a number together with 'track'")
        }
        let track = params.has("take")
            ? try ControlReferences.take(params, in: state)
            : try ControlReferences.track(params, in: state)
        guard track.clips.indices.contains(number &- 1) else {
            throw ControlError(.notFound, "\(track.kind == .take ? "Take" : "Track") \"\(state.recordingName(for: track))\" has no clip \(number) (it has \(track.clips.count)).", field: key)
        }
        return (track, track.clips[number - 1])
    }

    static func audioTrack(_ value: Any, in state: ProjectState, field: String) throws -> AudioTrack {
        let track = try ControlReferences.track(value, in: state, field: field)
        guard track.kind == .audio else {
            throw ControlError.invalid(field, "an audio track (\"\(track.name)\" is not one)")
        }
        return track
    }

    /// Where a clip command puts a clip: 'to_track' and / or 'to_take' (a
    /// take of 'to_track', or of the clip's own track). Nil when neither is
    /// given.
    static func destination(_ params: ControlParams, from source: AudioTrack, in state: ProjectState) throws -> AudioTrack? {
        let track = try params.raw("to_track").map { try audioTrack($0, in: state, field: "to_track") }
        guard params.has("to_take") else { return track }
        let parent = track ?? state.parentTrack(ofTake: source) ?? source
        return try ControlReferences.take(params, "to_take", of: parent, in: state)
    }

    static let toTakeSchema = ControlSchema.integer("Destination take number (of to_track, or of the clip's own track). From a take, to_track alone puts the clip on the track itself.")

    static func notRecording(_ state: ProjectState) throws {
        if state.audioEngine.isRecording || state.audioEngine.isRecordPass {
            throw ControlError(.recording, "Not possible while recording.", hint: "Stop first (transport.stop).")
        }
    }

    static func clipJSON(_ clip: AudioClip, on track: AudioTrack, in state: ProjectState) -> [String: Any] {
        var entry = StateSerializer.audioClip(clip, index: (track.clips.firstIndex { $0 === clip } ?? -1) + 1, in: state)
        // A clip in a take is named by its track and the take's number.
        let owner = state.parentTrack(ofTake: track) ?? track
        entry["track"] = owner.name
        entry["trackID"] = owner.id.uuidString
        if track.kind == .take { entry["take"] = track.takeNumber }
        return entry
    }

    /// A clip and, under "group", the ones on the group folder's other tracks
    /// that were changed with it.
    static func groupJSON(_ clips: [(track: AudioTrack, clip: AudioClip)], in state: ProjectState) -> [String: Any] {
        guard let first = clips.first else { return [:] }
        var entry = clipJSON(first.clip, on: first.track, in: state)
        if clips.count > 1 { entry["group"] = clips.dropFirst().map { clipJSON($0.clip, on: $0.track, in: state) } }
        return entry
    }

    /// Whether clips of `source` may go to `destination`: those of a group
    /// folder stay on their own track.
    static func checkStaysInGroup(from source: AudioTrack, to destination: AudioTrack, in state: ProjectState) throws {
        let owner = state.parentTrack(ofTake: source) ?? source
        guard let folder = state.groupFolder(of: source), (state.parentTrack(ofTake: destination) ?? destination) !== owner else { return }
        throw ControlError(.invalidParams, "Clips of the group folder \"\(folder.name)\" stay on their own tracks.", field: "to_track",
                           hint: "clip.duplicate with to_take copies them to another take of the same tracks.")
    }

    /// One Undo step around `edit`, then the engine catches up.
    static func edit<T>(_ state: ProjectState, _ edit: () throws -> T) rethrows -> T {
        state.beginClipEdit()
        defer {
            state.endClipEdit()
            state.audioEngine.syncAfterClipEdit(state.tracks, fxChannels: state.fxChannels)
        }
        return try edit()
    }

    static func curve(_ params: ControlParams, _ key: String) throws -> FadeCurve? {
        guard let value = params.raw(key) else { return nil }
        if let text = value as? String {
            switch text {
            case "auto": return .auto
            case "equal_power": return .equalPower
            case "linear": return .linear
            default: break
            }
        }
        if let number = value as? NSNumber, !ControlParams.isBool(number) {
            let midpoint = number.doubleValue
            guard FadeCurve.midpointRange.contains(midpoint) else {
                throw ControlError.invalid(key, "a midpoint from 0.05 to 0.95")
            }
            return .bend(midpoint: midpoint)
        }
        throw ControlError.invalid(key, "\"auto\", \"equal_power\", \"linear\" or a midpoint gain 0.05…0.95")
    }

    /// Positions from a single value or an array.
    static func positions(_ params: ControlParams, _ key: String, in state: ProjectState) throws -> [Double] {
        guard let value = params.raw(key) else { throw ControlError.missing(key) }
        let values = value as? [Any] ?? [value]
        guard !values.isEmpty else { throw ControlError.invalid(key, "one position or a list of them") }
        return try values.map { try ControlUnits.seconds(from: $0, in: state, field: key) }
    }

    // MARK: clip.*

    static var clipCommands: [ControlCommand] {
        [
            ControlCommand(
                "clip.list",
                "The audio clips of a track (or of every audio track); those in takes are listed by take.list: ID, number, start / end, length, gain, fades, mute, file. Numbers are layer order (later ones lie on top).",
                properties: ["track": ControlSchema.track],
                attributes: [.needsProject]
            ) { context in
                let state = context.state
                let tracks = try context.params.raw("track").map { [try ControlReferences.track($0, in: state)] }
                    ?? state.tracks.filter { $0.kind == .audio }
                return ["tracks": tracks.map { track in
                    ["track": track.name, "trackID": track.id.uuidString,
                     "clips": track.clips.map { clipJSON($0, on: track, in: state) }]
                }]
            },
            ControlCommand(
                "clip.import_audio",
                "Places an audio file (WAV, AIFF, …) on an audio track at a position (default: the playhead). The file is copied into the project's Recordings folder (converted to 24-bit WAV at the project rate if needed), so the original may be removed afterwards. In a group folder too, only this track gets the file. One Undo step. Returns the new clip.",
                properties: [
                    "path": ControlSchema.string("Absolute path of the audio file."),
                    "track": ControlSchema.track,
                    "take": ControlSchema.integer("Take number, to place the file in a take of the track."),
                    "at": ControlSchema.position,
                ],
                required: ["path", "track"],
                attributes: [.needsProject, .mutating, .stoppedOnly, .longRunning, .core]
            ) { context in
                let state = context.state
                let path = (try context.params.requiredString("path") as NSString).expandingTildeInPath
                let url = URL(fileURLWithPath: path)
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
                    throw ControlError(.notFound, "No file at \(path).", field: "path")
                }
                var track = try audioTrack(context.params.raw("track")!, in: state, field: "track")
                if context.params.has("take") {
                    track = try ControlReferences.take(context.params, "take", of: track, in: state)
                }
                let at = try ControlUnits.position(context.params, "at", in: state) ?? state.audioEngine.currentTime
                let clip = try state.controlImportAudio(url, into: track, at: at)
                return clipJSON(clip, on: track, in: state)
            },
            ControlCommand(
                "clip.move",
                "Moves a clip to a position and/or to another audio track or take. In a group folder the clips that go with it move too, in time only: they cannot change track or take.",
                properties: [
                    "clip": clipSchema, "track": ControlSchema.track, "take": takeSchema,
                    "to": ControlSchema.position,
                    "to_track": ControlSchema.string("Destination audio track (ID, number or name)."),
                    "to_take": toTakeSchema,
                ],
                required: ["clip"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                try notRecording(state)
                var (track, clip) = try clip(context.params, in: state)
                let members = state.groupClips(of: clip, on: track)
                let to = try ControlUnits.position(context.params, "to", in: state)
                let destination = try destination(context.params, from: track, in: state)
                guard to != nil || destination != nil else { throw ControlError.missing("to") }
                if let destination, destination !== track, let folder = state.groupFolder(of: track) {
                    throw ControlError(.invalidParams, "Clips of the group folder \"\(folder.name)\" move in time only.",
                                       field: context.params.has("to_track") ? "to_track" : "to_take",
                                       hint: "clip.duplicate with to_take copies them to another take of the same tracks.")
                }
                edit(state) {
                    if let destination, destination !== track,
                       let moved = track.removeClipForTransfer(id: clip.id) {
                        ProjectState.updateSourceTake(of: moved, from: track, to: destination)
                        destination.restoreClip(moved)
                        track = destination
                    }
                    if let to {
                        // All by the same time, none before the very start.
                        let delta = max(to - clip.startTime, -(members.map(\.clip.startTime).min() ?? 0))
                        for member in members { member.clip.startTime = max(0, member.clip.startTime + delta) }
                    }
                }
                return groupJSON([(track, clip)] + members.dropFirst(), in: state)
            },
            ControlCommand(
                "clip.trim",
                "Moves a clip's start and/or end edge (the audio stays in place on the timeline; edges cannot go past the recorded audio). In a group folder the clips that go with it are trimmed by the same time.",
                properties: ["clip": clipSchema, "track": ControlSchema.track, "take": takeSchema,
                             "start": ControlSchema.position, "end": ControlSchema.position],
                required: ["clip"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                try notRecording(state)
                let (track, clip) = try clip(context.params, in: state)
                let members = state.groupClips(of: clip, on: track)
                let newStart = try ControlUnits.position(context.params, "start", in: state) ?? clip.startTime
                let newEnd = try ControlUnits.position(context.params, "end", in: state) ?? (clip.startTime + clip.duration)
                // How far the edges can go before the first of the files ends.
                let fileStart = clip.startTime - (members.map(\.clip.sourceStartTime).min() ?? 0)
                let fileEnd = clip.startTime + clip.duration + (members.map {
                    max(0, $0.clip.originalDuration - $0.clip.sourceStartTime - $0.clip.duration)
                }.min() ?? 0)
                guard newStart >= fileStart - 0.0005 else {
                    throw ControlError.invalid("start", "at or after \(ControlUnits.bbtText(ticks: ControlUnits.ticks(seconds: max(0, fileStart), in: state), in: state)) (the audio begins there)")
                }
                guard newEnd <= fileEnd + 0.0005 else {
                    throw ControlError.invalid("end", "at or before \(ControlUnits.bbtText(ticks: ControlUnits.ticks(seconds: fileEnd, in: state), in: state)) (the audio ends there)")
                }
                guard newEnd - newStart >= AudioClip.minimumDuration else { throw ControlError.invalid("end", "at least 0.1 ms after the start") }
                edit(state) {
                    let startDelta = newStart - clip.startTime
                    let lengthDelta = min(newEnd, fileEnd) - newStart - clip.duration
                    for clip in members.map(\.clip) {
                        let fadeIn = clip.fadeInDuration, fadeOut = clip.fadeOutDuration
                        clip.setTrim(startTime: clip.startTime + startDelta,
                                     sourceStartTime: max(0, clip.sourceStartTime + startDelta),
                                     duration: clip.duration + lengthDelta)
                        clip.setFadeInDuration(fadeIn)
                        clip.setFadeOutDuration(fadeOut)
                    }
                }
                return groupJSON(members, in: state)
            },
            ControlCommand(
                "clip.split",
                "Splits a clip at one or more positions inside it. In a group folder the clips that go with it are split too. Returns the pieces.",
                properties: [
                    "clip": clipSchema, "track": ControlSchema.track, "take": takeSchema,
                    "at": ["description": "A position or a list of positions.",
                           "anyOf": [["type": "string"], ["type": "number"], ["type": "object"], ["type": "array"]]],
                ],
                required: ["clip", "at"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                try notRecording(state)
                let (track, clip) = try clip(context.params, in: state)
                let times = try positions(context.params, "at", in: state)
                let members = state.groupClips(of: clip, on: track)
                let start = members.map(\.clip.startTime).max() ?? 0
                let end = members.map { $0.clip.startTime + $0.clip.duration }.min() ?? 0
                for time in times where !(time - start >= AudioClip.minimumDuration && end - time >= AudioClip.minimumDuration) {
                    throw ControlError.invalid("at", "inside the clip (between its start and end, at least 0.1 ms from each)")
                }
                let selections = members.map(\.track.selectedClipIDs)
                let before = Set(members.flatMap { $0.track.clips.map(\.id) })
                edit(state) {
                    for (track, clip) in members {
                        // From the right: the left part keeps the clip's ID.
                        for time in Set(times).sorted(by: >) {
                            _ = track.splitClip(id: clip.id, at: time)
                        }
                    }
                }
                for (member, selection) in zip(members, selections) { member.track.selectedClipIDs = selection }
                let pieces = members.map { track, clip in
                    track.clips.filter { $0 === clip || !before.contains($0.id) }
                        .sorted { $0.startTime < $1.startTime }
                        .map { clipJSON($0, on: track, in: state) }
                }
                var result: [String: Any] = ["pieces": pieces[0]]
                if pieces.count > 1 { result["group"] = pieces.dropFirst().map { ["pieces": $0] } }
                return result
            },
            ControlCommand(
                "clip.delete",
                "Removes a clip (its file stays in Recordings, so Undo brings it back), in a group folder with the clips that go with it.",
                properties: ["clip": clipSchema, "track": ControlSchema.track, "take": takeSchema],
                required: ["clip"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                try notRecording(state)
                let (track, clip) = try clip(context.params, in: state)
                let members = state.groupClips(of: clip, on: track)
                edit(state) {
                    for (track, clip) in members { track.deleteClip(id: clip.id, removeFile: false) }
                }
                var result: [String: Any] = ["deleted": clip.id.uuidString, "track": track.name]
                if members.count > 1 {
                    result["group"] = members.dropFirst().map { ["deleted": $0.clip.id.uuidString, "track": state.recordingName(for: $0.track)] }
                }
                return result
            },
            ControlCommand(
                "clip.bring_to_top",
                "Puts a clip on top of all others on its track. Where clips overlap only the top one plays, and the crossfade lies at the top clip's edges. New seams without a fade get 10 ms. Clip numbers on the track change (they are layer order). In a group folder the clips that go with it are raised on their tracks.",
                properties: ["clip": clipSchema, "track": ControlSchema.track, "take": takeSchema],
                required: ["clip"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                try notRecording(state)
                let (track, clip) = try clip(context.params, in: state)
                let members = state.groupClips(of: clip, on: track)
                edit(state) {
                    for (track, clip) in members {
                        track.reorderClips(ClipLayering.raising([clip.id], primary: clip.id, in: track.clips.map(\.id)))
                    }
                }
                return groupJSON(members, in: state)
            },
            ControlCommand(
                "clip.duplicate",
                "Copies a clip to a position (default: right after it) and optionally another audio track or take. In a group folder the clips that go with it are copied too, each on its own track (to_take puts them in that take of each). Returns the copy.",
                properties: [
                    "clip": clipSchema, "track": ControlSchema.track, "take": takeSchema,
                    "at": ControlSchema.position,
                    "to_track": ControlSchema.string("Destination audio track (ID, number or name)."),
                    "to_take": toTakeSchema,
                ],
                required: ["clip"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                try notRecording(state)
                let (track, clip) = try clip(context.params, in: state)
                let at = try ControlUnits.position(context.params, "at", in: state) ?? (clip.startTime + clip.duration)
                let destination = try destination(context.params, from: track, in: state) ?? track
                try checkStaysInGroup(from: track, to: destination, in: state)
                let members = state.groupClips(of: clip, on: track)
                let copies = edit(state) {
                    members.map { source, member -> (track: AudioTrack, clip: AudioClip) in
                        var lane = destination
                        if source !== track {
                            // The same row of its own track.
                            let owner = state.parentTrack(ofTake: source) ?? source
                            lane = destination.kind == .take
                                ? state.takes(of: owner).first { $0.takeNumber == destination.takeNumber } ?? source
                                : owner
                        }
                        let copy = member.duplicate(at: max(0, at + member.startTime - clip.startTime))
                        ProjectState.updateSourceTake(of: copy, from: source, to: lane)
                        lane.restoreClip(copy)
                        return (lane, copy)
                    }
                }
                return groupJSON(copies, in: state)
            },
            ControlCommand(
                "clip.set",
                "Changes a clip's gain (dB, \"-inf\" silent, up to +36), fade-in / fade-out length (seconds) and curve (\"auto\", \"equal_power\", \"linear\" or a midpoint gain 0.05–0.95), or mute. In a group folder the clips that go with it get the same fades and mute, and their gain changes by the same number of dB: set the gain through one of them only.",
                properties: [
                    "clip": clipSchema, "track": ControlSchema.track, "take": takeSchema,
                    "gain_db": ControlSchema.number("Clip gain in dB, or \"-inf\"."),
                    "fade_in_sec": ControlSchema.number("Fade-in length in seconds."),
                    "fade_out_sec": ControlSchema.number("Fade-out length in seconds."),
                    "fade_in_curve": ["description": "auto, equal_power, linear, or a midpoint gain 0.05…0.95.",
                                      "anyOf": [["type": "string"], ["type": "number"]]],
                    "fade_out_curve": ["description": "auto, equal_power, linear, or a midpoint gain 0.05…0.95.",
                                       "anyOf": [["type": "string"], ["type": "number"]]],
                    "mute": ControlSchema.boolean("Mute the clip."),
                ],
                required: ["clip"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                let params = context.params
                try notRecording(state)
                let (track, clip) = try clip(params, in: state)
                let gain = try ControlUnits.decibels(params, "gain_db")
                let fadeIn = try params.double("fade_in_sec")
                let fadeOut = try params.double("fade_out_sec")
                for (key, value) in [("fade_in_sec", fadeIn), ("fade_out_sec", fadeOut)] {
                    if let value, value < 0 || value > clip.duration {
                        throw ControlError.invalid(key, "from 0 to the clip's length (\(String(format: "%.3f", clip.duration)) s)")
                    }
                }
                if let fadeIn, let fadeOut, fadeIn + fadeOut > clip.duration {
                    throw ControlError.invalid("fade_out_sec", "such that both fades fit in the clip")
                }
                let inCurve = try curve(params, "fade_in_curve")
                let outCurve = try curve(params, "fade_out_curve")
                let mute = try params.bool("mute")
                let members = state.groupClips(of: clip, on: track)
                if gain != nil || fadeIn != nil || fadeOut != nil || inCurve != nil || outCurve != nil {
                    edit(state) {
                        let handles = ClipHandleEdit(members.map(\.clip))
                        if let gain { handles.setGain(gain) }
                        if let fadeIn { handles.setFade(atStart: true, fadeIn) }
                        if let fadeOut { handles.setFade(atStart: false, fadeOut) }
                        if let inCurve { handles.setCurve(atStart: true, inCurve) }
                        if let outCurve { handles.setCurve(atStart: false, outCurve) }
                    }
                }
                // As in the clip menu: muting is not an Undo step.
                if let mute {
                    for clip in members.map(\.clip) where clip.isMuted != mute {
                        clip.isMuted = mute
                        state.audioEngine.setClipMuted(clip.id, muted: mute)
                    }
                }
                return groupJSON(members, in: state)
            },
            ControlCommand(
                "clip.normalize",
                "Sets a clip's gain so its loudest sample reaches 0 dBFS (the file is not changed). In a group folder the clips that go with it change by the same number of dB, the loudest reaching 0 dBFS, so their balance stays.",
                properties: ["clip": clipSchema, "track": ControlSchema.track, "take": takeSchema],
                required: ["clip"],
                attributes: [.needsProject, .mutating, .longRunning]
            ) { context in
                let state = context.state
                try notRecording(state)
                let (track, clip) = try clip(context.params, in: state)
                guard !clip.isFileMissing else { throw ControlError(.notFound, "The clip's file is missing.") }
                let members = state.groupClips(of: clip, on: track)
                try edit(state) { try state.normalizeGain(of: members.map(\.clip).filter { !$0.isFileMissing }) }
                return groupJSON(members, in: state)
            },
            ControlCommand(
                "clip.set_follow_tempo",
                "Audio clips follow the song's tempo by default: when it changes they are stretched to the bars they were recorded at, gradual changes included, at the same pitch. false takes a clip out, so it plays the recording as it is, still starting at its bar; true puts it back. The recording is not changed. In a group folder the clips that go with it follow too.",
                properties: ["clip": clipSchema, "track": ControlSchema.track, "take": takeSchema,
                             "value": ControlSchema.boolean("Stretch to follow the tempo.")],
                required: ["clip", "value"],
                attributes: [.needsProject, .mutating, .stoppedOnly, .longRunning]
            ) { context in
                let state = context.state
                let (track, clip) = try clip(context.params, in: state)
                let value = try TrackCommands.requiredBool(context.params, "value")
                let members = state.groupClips(of: clip, on: track)
                if let missing = members.first(where: \.clip.isFileMissing) {
                    throw ControlError(.notFound, "The clip's file is missing (\"\(state.recordingName(for: missing.track))\").")
                }
                state.setFollowTempo(value, [(track, clip)])
                return groupJSON(members, in: state)
            },
            ControlCommand(
                "clip.set_pitch",
                "Changes the pitch a clip is heard at, keeping its length, e.g. to correct an off-pitch phrase: split it out first (clip.split, best at breaths or between notes). The value replaces the present one (pitchSemitones in clip.list) and counts from the recording, which is not changed; 0 goes back to it. In a group folder the clips that go with it get the same pitch: send it for one of them only.",
                properties: ["clip": clipSchema, "track": ControlSchema.track, "take": takeSchema,
                             "semitones": ControlSchema.number("-12 to 12, to a hundredth (one cent): -0.2 is 20 cents lower."),
                             "keep_formants": ControlSchema.boolean("Keeps a voice's character when moving it far. Left out: as it is now, off at first.")],
                required: ["clip", "semitones"],
                attributes: [.needsProject, .mutating, .longRunning]
            ) { context in
                let state = context.state
                try notRecording(state)
                guard state.canChangeClipPitch else {
                    throw ControlError(.busy, "MyDAW is finishing a recording.", hint: "Wait a moment and try again.")
                }
                let (track, clip) = try clip(context.params, in: state)
                guard let semitones = try context.params.double("semitones") else { throw ControlError.missing("semitones") }
                let keepsFormants = try context.params.bool("keep_formants")
                let cents = (semitones * 100).rounded()
                guard abs(cents) <= Double(ClipPitch.centsRange.upperBound) else {
                    throw ControlError.invalid("semitones", "from -12 to 12")
                }
                let members = state.groupClips(of: clip, on: track)
                if let missing = members.first(where: \.clip.isFileMissing) {
                    throw ControlError(.notFound, "The clip's file is missing (\"\(state.recordingName(for: missing.track))\").")
                }
                let pitch = ClipPitch(cents: Int(cents), keepsFormants: keepsFormants ?? clip.tempo?.pitch?.keepsFormants ?? false)
                if members.contains(where: { $0.clip.tempo?.pitch != pitch }) {
                    state.setPitch(of: [(track, clip)]) { _ in pitch }
                }
                return groupJSON(members, in: state)
            },
            ControlCommand(
                "clip.reverse",
                "Reverses a clip's audio (written as a new file in Recordings; Undo goes back to the original). In a group folder the clips that go with it are reversed too: send it for one of them only.",
                properties: ["clip": clipSchema, "track": ControlSchema.track, "take": takeSchema],
                required: ["clip"],
                attributes: [.needsProject, .mutating, .longRunning]
            ) { context in
                let state = context.state
                try notRecording(state)
                let (track, clip) = try clip(context.params, in: state)
                let members = state.groupClips(of: clip, on: track)
                if let missing = members.first(where: \.clip.isFileMissing) {
                    throw ControlError(.notFound, "The clip's file is missing (\"\(state.recordingName(for: missing.track))\").")
                }
                try edit(state) {
                    for member in members { try state.reverseAudio(of: member.clip) }
                }
                return groupJSON(members, in: state)
            },
        ]
    }

    // MARK: range.*

    static func rangeCommand(_ name: String, _ summary: String, _ operation: @escaping (AudioTrack, Double, Double) -> Void) -> ControlCommand {
        ControlCommand(
            name,
            summary + " A track in a group folder brings the group's other audio tracks with it.",
            properties: [
                "start": ControlSchema.position,
                "end": ControlSchema.position,
                "tracks": ["type": "array", "description": "Audio tracks (ID, number or name). Default: every audio track.",
                           "items": ["anyOf": [["type": "string"], ["type": "integer"]]]],
                "take": ControlSchema.integer("Take number: works in this take of the one track given in 'tracks' instead."),
            ],
            required: ["start", "end"],
            attributes: [.needsProject, .mutating]
        ) { context in
            let state = context.state
            try notRecording(state)
            guard let start = try ControlUnits.position(context.params, "start", in: state),
                  let end = try ControlUnits.position(context.params, "end", in: state) else {
                throw ControlError.missing("start")
            }
            guard end - start >= 0.001 else { throw ControlError.invalid("end", "after 'start'") }
            var tracks = try context.params.array("tracks")?.map { try audioTrack($0, in: state, field: "tracks") }
                ?? state.tracks.filter { $0.kind == .audio }
            if context.params.has("take") {
                guard context.params.has("tracks"), tracks.count == 1 else {
                    throw ControlError.invalid("tracks", "exactly one track together with 'take'")
                }
                tracks = [try ControlReferences.take(context.params, "take", of: tracks[0], in: state)]
            }
            // Every track of a group once.
            var seen = Set<UUID>()
            tracks = tracks.flatMap(state.groupLanes(of:)).filter { seen.insert($0.id).inserted }
            let selections = tracks.map(\.selectedClipIDs)
            edit(state) {
                for track in tracks { operation(track, start, end) }
            }
            for (track, selection) in zip(tracks, selections) {
                let ids = Set(track.clips.map(\.id))
                track.selectedClipIDs = selection.intersection(ids)
            }
            return ["tracks": tracks.map { track in
                ["track": state.recordingName(for: track), "clips": track.clips.map { clipJSON($0, on: track, in: state) }]
            }]
        }
    }

    static var rangeCommands: [ControlCommand] {
        [
            rangeCommand("range.split", "Splits the audio clips at both edges of a time range.") { track, start, end in
                _ = track.splitAudio(at: [start, end])
            },
            rangeCommand("range.delete", "Removes the audio inside a time range (leaving silence, nothing shifts).") { track, start, end in
                _ = track.removeAudio(from: start, to: end)
            },
            rangeCommand("range.crop", "Keeps only the audio inside a time range on the tracks.") { track, start, end in
                _ = track.cropAudio(from: start, to: end)
            },
        ]
    }

    // MARK: edit.*

    static func historyJSON(_ state: ProjectState) -> [String: Any] {
        ["canUndo": state.canUndo, "canRedo": state.canRedo]
    }

    static var undoCommands: [ControlCommand] {
        [
            ControlCommand(
                "edit.can_undo",
                "Whether Undo and Redo are possible. Undo covers clip, MIDI and automation edits, not track or mixer changes.",
                attributes: [.needsProject]
            ) { context in
                historyJSON(context.state)
            },
            ControlCommand(
                "edit.undo",
                "Undoes the last clip, MIDI or automation edit (the user's or an external one), as Edit > Undo.",
                attributes: [.needsProject, .mutating, .stoppedOnly, .core]
            ) { context in
                guard context.state.canUndo else { throw ControlError(.invalidParams, "There is nothing to undo.") }
                context.state.undo()
                return historyJSON(context.state)
            },
            ControlCommand(
                "edit.redo",
                "Redoes the last undone edit.",
                attributes: [.needsProject, .mutating, .stoppedOnly]
            ) { context in
                guard context.state.canRedo else { throw ControlError(.invalidParams, "There is nothing to redo.") }
                context.state.redo()
                return historyJSON(context.state)
            },
        ]
    }
}
