import Foundation

/// Tracks, folders, buses, FX channels, sends and the mixer
/// (docs/AI_CONTROL_PLAN_en.md §5.3, §5.4, §5.8). None of these is in MyDAW's
/// Undo history, as with the same operations in the UI.
@MainActor
enum TrackCommands {
    static var all: [ControlCommand] {
        trackCommands + folderCommands + busAndFXCommands + mixerCommands
    }

    // MARK: Shared parameter readers

    /// A fader level in dB, at most +6 dB (the fader's top).
    static func faderGain(_ params: ControlParams, _ key: String) throws -> Float? {
        guard let db = try ControlUnits.decibels(params, key) else { return nil }
        let maximum = Double(ControlUnits.decibels(MixerGain.maximum))
        guard db <= maximum + 0.001 else {
            throw ControlError.invalid(key, "at most +\(String(format: "%.0f", maximum)) dB")
        }
        return min(MixerGain.maximum, ControlUnits.gain(decibels: db))
    }

    /// Pan from -100 (left) to +100 (right).
    static func pan(_ params: ControlParams, _ key: String) throws -> Float? {
        guard let value = try params.double(key) else { return nil }
        guard (-100...100).contains(value) else { throw ControlError.invalid(key, "from -100 (left) to 100 (right)") }
        return Float(value / 100)
    }

    static func requiredBool(_ params: ControlParams, _ key: String) throws -> Bool {
        guard let value = try params.bool(key) else { throw ControlError.missing(key) }
        return value
    }

    static func trackJSON(_ track: AudioTrack, in state: ProjectState) -> [String: Any] {
        StateSerializer.track(track, index: ControlReferences.arrangerIndex(of: track, in: state), in: state, full: false)
    }

    static func folderJSON(_ folder: TrackFolder, in state: ProjectState) -> [String: Any] {
        let folders = ControlReferences.folders(state)
        return [
            "index": (folders.firstIndex { $0 === folder } ?? -1) + 1,
            "id": folder.id.uuidString,
            "name": folder.name,
            "group": folder.isGroup,
            "open": folder.isOpen,
            "mute": folder.isMuted,
            "solo": folder.isSoloed,
            "tracks": state.tracks(in: folder).map(\.name),
        ]
    }

    static let trackAndValue: [String: Any] = ["track": ControlSchema.track, "value": ControlSchema.boolean("On (true) or off (false).")]

    // MARK: track.*

    static var trackCommands: [ControlCommand] {
        [
            ControlCommand(
                "track.list",
                "The tracks in arranger order, with kind, level, pan, M/S, output, inserts and sends. Buses are listed separately.",
                attributes: [.needsProject]
            ) { context in
                let state = context.state
                return [
                    "tracks": ControlReferences.arrangerTracks(state).map { trackJSON($0, in: state) },
                    "buses": state.buses.map { trackJSON($0, in: state) },
                ]
            },
            ControlCommand(
                "track.add",
                "Adds an audio or instrument track (at the end unless 'before' or 'folder' is given). For an instrument track give 'instrument' (a name from plugin.list_available type \"instrument\"). Returns the new track. Not undoable.",
                properties: [
                    "kind": ControlSchema.string("audio (default) or instrument.", enum: ["audio", "instrument"]),
                    "name": ControlSchema.string("Track name (default: Audio n / the instrument's name)."),
                    "instrument": ControlSchema.string("Instrument plug-in name, for kind instrument."),
                    "channels": ControlSchema.string("mono or stereo (default), audio tracks.", enum: ["mono", "stereo"]),
                    "before": ControlSchema.track,
                    "folder": ControlSchema.string("Folder (ID, number or name) to put the track in, at its end."),
                    "color": ControlSchema.string("\"#RRGGBB\" or red, orange, yellow, green, cyan, blue, purple, pink, gray."),
                ],
                attributes: [.needsProject, .mutating, .core]
            ) { context in
                let state = context.state
                let params = context.params
                let kindText = try params.string("kind") ?? (params.has("instrument") ? "instrument" : "audio")
                guard let kind = ["audio": TrackKind.audio, "instrument": .instrument][kindText] else {
                    throw ControlError.invalid("kind", "\"audio\" or \"instrument\"")
                }
                var instrument: TrackPluginDescriptor?
                if kind == .instrument {
                    guard state.canChangeInstrument else {
                        throw ControlError(.engineRunning, "Instrument tracks are added only while stopped.", hint: "Stop first (transport.stop).")
                    }
                    if let name = try params.string("instrument") {
                        instrument = try ControlReferences.plugin(name, in: state.pluginManager.availableInstruments, kindName: "instrument", field: "instrument")
                    }
                }
                let mode: ChannelMode = try params.string("channels") == "mono" ? .mono : .stereo
                let before = try params.raw("before").map { try ControlReferences.track($0, in: state, field: "before") }
                let folder = try params.raw("folder").map { try ControlReferences.folder($0, in: state) }
                let color = try ControlColors.color(params, "color")
                let track = state.controlAddTrack(
                    kind: kind,
                    name: try params.string("name"),
                    mode: mode,
                    instrument: instrument,
                    place: state.controlTrackPlace(before: before, folder: folder)
                )
                if let color { track.color = color }
                return trackJSON(track, in: state)
            },
            ControlCommand(
                "track.delete",
                "Deletes a track (or bus) with its clips, plug-ins and sends.",
                properties: ["track": ControlSchema.track],
                required: ["track"],
                attributes: [.needsProject, .mutating, .destructive],
                confirmation: { context in
                    let name = (try? ControlReferences.track(context.params, in: context.state))?.name ?? "the track"
                    return "Deleting \"\(name)\" removes its clips, plug-ins and sends. This cannot be undone."
                }
            ) { context in
                let state = context.state
                let track = try ControlReferences.track(context.params, in: state)
                if state.audioEngine.isRecordingLocked && track.isRecordArmed {
                    throw ControlError(.recording, "The track is being recorded.")
                }
                state.deleteTrack(id: track.id)
                return ["deleted": track.name]
            },
            ControlCommand(
                "track.duplicate",
                "Adds a copy of a track right below it, with its settings, clips, plug-ins and sends, and its takes unless without_takes is true (then the copy is an ordinary track; the copy of a track in a group folder goes below the folder). Returns the copy.",
                properties: ["track": ControlSchema.track,
                             "without_takes": ControlSchema.boolean("Leave out the takes (default false).")],
                required: ["track"],
                attributes: [.needsProject, .mutating, .stoppedOnly]
            ) { context in
                let state = context.state
                let track = try ControlReferences.track(context.params, in: state)
                let withoutTakes = try context.params.bool("without_takes") ?? false
                guard let id = state.controlDuplicateRow(id: track.id, withoutTakes: withoutTakes),
                      let copy = state.tracks.first(where: { $0.id == id }) else {
                    throw ControlError(.internalError, "The track could not be duplicated.")
                }
                return trackJSON(copy, in: state)
            },
            ControlCommand(
                "track.move",
                "Moves a track before another track, into a folder (at its end), or to the end. 'folder': null takes it out of its folder. A track with takes cannot go into a group folder; one put in a group with takes gets the same takes, empty.",
                properties: [
                    "track": ControlSchema.track,
                    "before": ControlSchema.track,
                    "folder": ControlSchema.string("Folder (ID, number or name), or null for none."),
                ],
                required: ["track"],
                attributes: [.needsProject, .mutating, .destructive],
                confirmation: { context in
                    // A bad reference: the handler answers.
                    guard let track = try? ControlReferences.track(context.params, in: context.state),
                          let place = try? movePlace(of: track, context.params, in: context.state),
                          context.state.groupMoveRefusal(of: track, to: place.folderID) == nil,
                          let question = context.state.groupMoveQuestion(of: track, to: place.folderID) else { return nil }
                    switch question {
                    case .leavesWithTakes:
                        return "Track \"\(track.name)\" and its takes stay, but a track with takes cannot be put in a group folder again."
                    case .getsTakes(let folder):
                        return "In the group folder \"\(folder.name)\" track \"\(track.name)\" gets the same takes as the others, empty (its clips stay on the track). Take mode cannot be turned off again."
                    }
                }
            ) { context in
                let state = context.state
                let params = context.params
                let track = try ControlReferences.track(params, in: state)
                guard !track.kind.isMixerOnly else { throw ControlError.invalid("track", "an arranger track (not a bus)") }
                let (folderID, beforeRowID) = try movePlace(of: track, params, in: state)
                switch state.groupMoveRefusal(of: track, to: folderID) {
                case .hasTakes:
                    throw ControlError(.invalidParams, "Track \"\(track.name)\" has takes, so it cannot be put in a group folder.", field: "folder",
                                       hint: "track.duplicate with without_takes makes a copy that can.")
                case .notStopped:
                    throw ControlError(.engineRunning, "A track is put in a group with takes only while stopped.", hint: "Stop first (transport.stop).")
                case nil:
                    break
                }
                state.moveTrack(id: track.id, beforeRowID: beforeRowID, folderID: folderID)
                return trackJSON(track, in: state)
            },
            ControlCommand(
                "track.set",
                "Changes a track's name, color, channels (mono / stereo), input (hardware channel from 1) or output (\"MASTER\", a bus name, or for an instrument output its instrument track).",
                properties: [
                    "track": ControlSchema.track,
                    "name": ControlSchema.string("New name."),
                    "color": ControlSchema.string("\"#RRGGBB\" or a color name."),
                    "channels": ControlSchema.string("mono or stereo.", enum: ["mono", "stereo"]),
                    "input": ControlSchema.integer("Hardware input channel, from 1 (a stereo pair starts on an odd channel)."),
                    "output": ControlSchema.string("\"MASTER\" or a destination channel's name."),
                ],
                required: ["track"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                let params = context.params
                let track = try ControlReferences.track(params, in: state)
                let color = try ControlColors.color(params, "color")
                if let name = try params.string("name") {
                    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { throw ControlError.invalid("name", "a non-empty name") }
                    track.name = trimmed
                }
                if let color { track.color = color }
                if let channels = try params.string("channels") {
                    guard track.kind == .audio else { throw ControlError.invalid("channels", "only for audio tracks") }
                    state.setInputRouting(for: track, channelMode: channels == "mono" ? .mono : .stereo)
                }
                if let input = try params.int("input") {
                    guard track.kind == .audio else { throw ControlError.invalid("input", "only for audio tracks") }
                    guard input >= 1 else { throw ControlError.invalid("input", "a channel from 1") }
                    state.setInputRouting(for: track, inputChannelIndex: input - 1)
                }
                if let output = try params.string("output") {
                    guard state.canChangeRouting else {
                        throw ControlError(.engineRunning, "The output is changed only while stopped.", hint: "Stop first (transport.stop).")
                    }
                    if output.uppercased() == "MASTER" {
                        state.setOutputDestination(nil, for: track)
                    } else {
                        let choices = state.outputDestinations(for: track)
                        guard let destination = choices.first(where: { $0.name == output || $0.id.uuidString == output }) else {
                            throw ControlError(.notFound, "\"\(output)\" is not a possible output for this track.", field: "output",
                                               data: ["choices": ["MASTER"] + choices.map(\.name)])
                        }
                        state.setOutputDestination(destination.id, for: track)
                    }
                }
                return trackJSON(track, in: state)
            },
            ControlCommand(
                "track.set_volume",
                "Sets a track's (or bus's) fader in dB (\"-inf\" for silence, at most +6).",
                properties: ["track": ControlSchema.track, "db": ControlSchema.number("Level in dB, or \"-inf\".")],
                required: ["track", "db"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let track = try ControlReferences.track(context.params, in: context.state)
                guard let gain = try faderGain(context.params, "db") else { throw ControlError.missing("db") }
                context.state.controlSetVolume(gain, for: track)
                return trackJSON(track, in: context.state)
            },
            ControlCommand(
                "track.set_pan",
                "Sets a track's pan from -100 (left) to +100 (right).",
                properties: ["track": ControlSchema.track, "pan": ControlSchema.number("-100 … 100.")],
                required: ["track", "pan"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let track = try ControlReferences.track(context.params, in: context.state)
                guard let pan = try pan(context.params, "pan") else { throw ControlError.missing("pan") }
                context.state.controlSetPan(pan, for: track)
                return trackJSON(track, in: context.state)
            },
            ControlCommand(
                "track.set_mute",
                "Turns a track's M on or off. A track held muted by its folder's M stays muted.",
                properties: trackAndValue,
                required: ["track", "value"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let track = try ControlReferences.track(context.params, in: context.state)
                context.state.controlSetMute(try requiredBool(context.params, "value"), for: track)
                return trackJSON(track, in: context.state)
            },
            ControlCommand(
                "track.set_solo",
                "Turns a track's S on or off.",
                properties: trackAndValue,
                required: ["track", "value"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let track = try ControlReferences.track(context.params, in: context.state)
                context.state.controlSetSolo(try requiredBool(context.params, "value"), for: track)
                return trackJSON(track, in: context.state)
            },
            ControlCommand(
                "track.set_record_arm",
                "Arms a track for recording (or disarms it). Not while recording.",
                properties: trackAndValue,
                required: ["track", "value"],
                attributes: [.needsProject]
            ) { context in
                let state = context.state
                let track = try ControlReferences.track(context.params, in: state)
                guard !track.kind.isMixerOnly else { throw ControlError.invalid("track", "an audio or instrument track") }
                if state.audioEngine.isRecordingLocked { throw ControlError(.recording, "Not while recording.") }
                guard !track.hasTakes else {
                    throw ControlError(.invalidParams, "Track \"\(track.name)\" is in take mode; recording goes to one of its takes.",
                                       hint: "Arm a take with take.set_record_arm.")
                }
                if track.isRecordArmed != (try requiredBool(context.params, "value")) {
                    state.toggleRecordArm(for: track)
                }
                return trackJSON(track, in: state)
            },
            ControlCommand(
                "track.set_input_monitor",
                "Turns input monitoring (the I button) on or off for an audio track.",
                properties: trackAndValue,
                required: ["track", "value"],
                attributes: [.needsProject]
            ) { context in
                let state = context.state
                let track = try ControlReferences.track(context.params, in: state)
                guard track.kind == .audio else { throw ControlError.invalid("track", "an audio track") }
                if track.isInputMonitoring != (try requiredBool(context.params, "value")) {
                    state.toggleInputMonitoring(for: track)
                }
                return trackJSON(track, in: state)
            },
            ControlCommand(
                "track.set_instrument",
                "Replaces an instrument track's instrument (null removes it). Its plug-in window is not opened.",
                properties: ["track": ControlSchema.track, "instrument": ControlSchema.string("Instrument name, or null.")],
                required: ["track"],
                attributes: [.needsProject, .mutating, .stoppedOnly]
            ) { context in
                let state = context.state
                let track = try ControlReferences.track(context.params, in: state)
                guard track.kind == .instrument else { throw ControlError.invalid("track", "an instrument track") }
                let instrument = try context.params.string("instrument").map {
                    try ControlReferences.plugin($0, in: state.pluginManager.availableInstruments, kindName: "instrument", field: "instrument")
                }
                state.controlSetInstrument(instrument, for: track)
                return trackJSON(track, in: state)
            },
        ]
    }

    /// Where track.move puts a track.
    private static func movePlace(
        of track: AudioTrack, _ params: ControlParams, in state: ProjectState
    ) throws -> (folderID: UUID?, beforeRowID: UUID?) {
        let before = try params.raw("before").map { try ControlReferences.track($0, in: state, field: "before") }
        guard params.values.keys.contains("folder") else {
            return (before.map(\.folderID) ?? track.folderID, before?.id)
        }
        guard let value = params.raw("folder") else { return (nil, before?.id) }
        let folder = try ControlReferences.folder(value, in: state)
        if let before { return (folder.id, before.id) }
        // The row after the folder; not the track itself or its takes, when it
        // lies right below.
        let next = state.rows[state.endOfFolderIndex(folder)...].first {
            $0.id != track.id && $0.track?.parentTrackID != track.id
        }
        return (folder.id, next?.id)
    }

    /// What is lost when a group is turned off or its folder removed.
    private static func groupLoss(of folder: TrackFolder, in state: ProjectState) -> String? {
        guard folder.isGroup, !state.tracksWithTakes(in: folder).isEmpty else { return nil }
        return "The tracks of the group folder \"\(folder.name)\" and their takes stay, but tracks with takes cannot be put in a group again."
    }

    /// Turning a folder's group on or off, as its G button does. Clips that
    /// do not start and end together are filled with silence first.
    private static func setGroup(_ isGroup: Bool, for folder: TrackFolder, in state: ProjectState) throws {
        guard folder.isGroup != isGroup else { return }
        guard state.canChangeTakes else {
            throw ControlError(.engineRunning, "A group is turned on or off only while stopped.", hint: "Stop first (transport.stop).")
        }
        if isGroup {
            let withTakes = state.tracksWithTakes(in: folder)
            guard withTakes.isEmpty else {
                throw ControlError(.invalidParams, "Folder \"\(folder.name)\" cannot become a group: these tracks have takes: \(withTakes.map(\.name).joined(separator: ", ")).",
                                   field: "group", hint: "track.duplicate or folder.duplicate with without_takes makes copies that can.",
                                   data: ["tracks": withTakes.map(\.name)])
            }
            if !state.areClipsAligned(state.audioTracks(in: folder)) {
                do {
                    try state.alignClips(in: folder)
                } catch {
                    throw ControlError(.internalError, "The clips could not be aligned, so the group was not made: \(error.localizedDescription)")
                }
            }
        }
        state.setGroup(isGroup, for: folder)
    }

    // MARK: folder.*

    static var folderCommands: [ControlCommand] {
        [
            ControlCommand(
                "folder.add",
                "Adds an empty folder before a track that is not in a folder (or at the end). Put tracks in with track.move.",
                properties: ["name": ControlSchema.string("Folder name."), "before": ControlSchema.track,
                             "color": ControlSchema.string("\"#RRGGBB\" or a color name.")],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                let before = try context.params.raw("before").map { try ControlReferences.track($0, in: state, field: "before") }
                if let before, before.folderID != nil {
                    throw ControlError.invalid("before", "a track outside any folder (folders do not nest)")
                }
                let color = try ControlColors.color(context.params, "color")
                guard let folder = state.controlAddFolder(name: try context.params.string("name"), beforeRowID: before?.id) else {
                    throw ControlError(.internalError, "The folder could not be added.")
                }
                if let color { folder.color = color }
                return folderJSON(folder, in: state)
            },
            ControlCommand(
                "folder.delete",
                "Removes a folder. Its tracks are kept and stay where they are, out of the folder.",
                properties: ["folder": ControlSchema.string("Folder ID, number or name.")],
                required: ["folder"],
                attributes: [.needsProject, .mutating, .destructive],
                confirmation: { context in
                    guard let folder = try? ControlReferences.folder(context.params.raw("folder")!, in: context.state) else { return nil }
                    return groupLoss(of: folder, in: context.state)
                }
            ) { context in
                let folder = try ControlReferences.folder(context.params.raw("folder")!, in: context.state)
                context.state.deleteFolder(id: folder.id)
                return ["deleted": folder.name]
            },
            ControlCommand(
                "folder.duplicate",
                "Copies a folder with its tracks, right below it. With without_takes the copies are ordinary tracks and the new folder is not a group, but can become one.",
                properties: ["folder": ControlSchema.string("Folder ID, number or name."),
                             "without_takes": ControlSchema.boolean("Leave out the takes (default false).")],
                required: ["folder"],
                attributes: [.needsProject, .mutating, .stoppedOnly]
            ) { context in
                let state = context.state
                let folder = try ControlReferences.folder(context.params.raw("folder")!, in: state)
                let withoutTakes = try context.params.bool("without_takes") ?? false
                guard let id = state.controlDuplicateRow(id: folder.id, withoutTakes: withoutTakes), let copy = state.folder(withID: id) else {
                    throw ControlError(.internalError, "The folder could not be duplicated.")
                }
                return folderJSON(copy, in: state)
            },
            ControlCommand(
                "folder.move",
                "Moves a folder with its tracks before a track outside any folder, or to the end.",
                properties: ["folder": ControlSchema.string("Folder ID, number or name."), "before": ControlSchema.track],
                required: ["folder"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                let folder = try ControlReferences.folder(context.params.raw("folder")!, in: state)
                let before = try context.params.raw("before").map { try ControlReferences.track($0, in: state, field: "before") }
                if let before, before.folderID != nil {
                    throw ControlError.invalid("before", "a track outside any folder")
                }
                state.moveFolder(id: folder.id, beforeRowID: before?.id)
                return folderJSON(folder, in: state)
            },
            ControlCommand(
                "folder.set",
                "Changes a folder's name, color, open/closed, M or S (the folder's M / S hold all its tracks), or group: in a group folder the audio tracks (the microphones of a drum kit, say) are recorded, edited and comped together, while the mixer stays per track. Only a folder whose tracks have no takes can become a group.",
                properties: [
                    "folder": ControlSchema.string("Folder ID, number or name."),
                    "name": ControlSchema.string("New name."),
                    "color": ControlSchema.string("\"#RRGGBB\" or a color name."),
                    "open": ControlSchema.boolean("Open (true) or closed."),
                    "mute": ControlSchema.boolean("Folder M."),
                    "solo": ControlSchema.boolean("Folder S."),
                    "group": ControlSchema.boolean("Group (the G button). Only while stopped."),
                ],
                required: ["folder"],
                attributes: [.needsProject, .mutating, .destructive],
                confirmation: { context in
                    let state = context.state
                    guard let folder = try? ControlReferences.folder(context.params.raw("folder")!, in: state),
                          let group = try? context.params.bool("group"), group != folder.isGroup,
                          state.canChangeTakes else { return nil }
                    guard group else { return groupLoss(of: folder, in: state) }
                    guard state.tracksWithTakes(in: folder).isEmpty,
                          !state.areClipsAligned(state.audioTracks(in: folder)) else { return nil }
                    return "The clips in \"\(folder.name)\" do not start and end together. They are filled with silence up to the longest clip, as new files; the recordings are not changed, and Undo brings the original clips back."
                }
            ) { context in
                let state = context.state
                let params = context.params
                let folder = try ControlReferences.folder(params.raw("folder")!, in: state)
                let color = try ControlColors.color(params, "color")
                // First: when it is refused, nothing else has been changed.
                if let group = try params.bool("group") { try setGroup(group, for: folder, in: state) }
                if let name = try params.string("name")?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                    folder.name = name
                }
                if let color { folder.color = color }
                if let open = try params.bool("open"), folder.isOpen != open { state.toggleFolderOpen(folder) }
                if let mute = try params.bool("mute"), folder.isMuted != mute { state.toggleMute(for: folder) }
                if let solo = try params.bool("solo"), folder.isSoloed != solo { state.toggleSolo(for: folder) }
                return folderJSON(folder, in: state)
            },
        ]
    }

    // MARK: bus.*, fx.*, send.*

    static func fxJSON(_ channel: FXChannel, in state: ProjectState) -> [String: Any] {
        [
            "index": (state.fxChannels.firstIndex { $0 === channel } ?? -1) + 1,
            "id": channel.id.uuidString,
            "name": channel.name,
            "volumeDB": ControlUnits.decibels(channel.volume),
            "pan": StateSerializer.pan(channel.pan),
            "mute": channel.isMuted,
            "solo": channel.isSoloed,
            "inserts": StateSerializer.plugins(channel.plugins, full: false),
        ]
    }

    static var busAndFXCommands: [ControlCommand] {
        [
            ControlCommand(
                "bus.add",
                "Adds a bus (a mixer channel other channels can output to; see track.set output). Returns it.",
                properties: ["name": ControlSchema.string("Bus name.")],
                attributes: [.needsProject, .mutating, .stoppedOnly]
            ) { context in
                guard let bus = context.state.controlAddBus(name: try context.params.string("name")) else {
                    throw ControlError(.internalError, "The bus could not be added.")
                }
                return trackJSON(bus, in: context.state)
            },
            ControlCommand(
                "bus.delete",
                "Deletes a bus; channels going to it go to MASTER.",
                properties: ["bus": ControlSchema.string("Bus ID or name.")],
                required: ["bus"],
                attributes: [.needsProject, .mutating, .destructive, .stoppedOnly],
                confirmation: { context in
                    let name = (context.params.raw("bus") as? String) ?? "the bus"
                    return "Deleting \"\(name)\" removes its plug-ins and sends; channels going to it go to MASTER. This cannot be undone."
                }
            ) { context in
                let bus = try ControlReferences.bus(context.params.raw("bus")!, in: context.state)
                context.state.deleteTrack(id: bus.id)
                return ["deleted": bus.name]
            },
            ControlCommand(
                "fx.add",
                "Adds an FX channel (tracks reach it through send.set). Returns it.",
                properties: ["name": ControlSchema.string("FX channel name (default FX n).")],
                attributes: [.needsProject, .mutating]
            ) { context in
                guard let channel = context.state.controlAddFXChannel(name: try context.params.string("name")) else {
                    throw ControlError(.internalError, "The FX channel could not be added.")
                }
                return fxJSON(channel, in: context.state)
            },
            ControlCommand(
                "fx.delete",
                "Removes an FX channel with its plug-ins and every send to it.",
                properties: ["fx": ControlSchema.string("FX channel ID, number or name.")],
                required: ["fx"],
                attributes: [.needsProject, .mutating, .destructive],
                confirmation: { context in
                    let name = (try? ControlReferences.fxChannel(context.params.raw("fx") ?? "", in: context.state))?.name ?? "the FX channel"
                    return "Removing \"\(name)\" removes its plug-ins and every track's send to it. This cannot be undone."
                }
            ) { context in
                let channel = try ControlReferences.fxChannel(context.params.raw("fx")!, in: context.state)
                context.state.removeFXChannel(id: channel.id)
                return ["deleted": channel.name]
            },
            ControlCommand(
                "fx.set",
                "Changes an FX channel's name, level (dB), pan, M or S.",
                properties: [
                    "fx": ControlSchema.string("FX channel ID, number or name."),
                    "name": ControlSchema.string("New name."),
                    "db": ControlSchema.number("Level in dB, or \"-inf\"."),
                    "pan": ControlSchema.number("-100 … 100."),
                    "mute": ControlSchema.boolean("M."),
                    "solo": ControlSchema.boolean("S."),
                ],
                required: ["fx"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                let params = context.params
                let channel = try ControlReferences.fxChannel(params.raw("fx")!, in: state)
                let gain = try faderGain(params, "db")
                let panValue = try pan(params, "pan")
                if let name = try params.string("name") { state.renameFXChannel(id: channel.id, to: name) }
                state.controlUpdateFXChannel(channel, volume: gain, pan: panValue,
                                             muted: try params.bool("mute"), soloed: try params.bool("solo"))
                return fxJSON(channel, in: state)
            },
            ControlCommand(
                "send.set",
                "Sets a track's send to an FX channel in dB (\"-inf\" turns it off).",
                properties: ["track": ControlSchema.track, "fx": ControlSchema.string("FX channel ID, number or name."),
                             "db": ControlSchema.number("Send level in dB, or \"-inf\".")],
                required: ["track", "fx", "db"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                let track = try ControlReferences.track(context.params, in: state)
                let channel = try ControlReferences.fxChannel(context.params.raw("fx")!, in: state)
                guard let gain = try faderGain(context.params, "db") else { throw ControlError.missing("db") }
                state.setSend(trackID: track.id, fxChannelID: channel.id, level: gain)
                return trackJSON(track, in: state)
            },
        ]
    }

    // MARK: mixer.*, master.*

    static func peakJSON(_ peak: StereoPeak) -> [String: Any] {
        ["leftDB": ControlUnits.decibels(peak.left), "rightDB": ControlUnits.decibels(peak.right)]
    }

    static var mixerCommands: [ControlCommand] {
        [
            ControlCommand(
                "mixer.get",
                "Every channel's level, pan, M/S, sends and inserts: tracks, buses, FX channels and MASTER.",
                attributes: [.needsProject]
            ) { context in
                let state = StateSerializer.state(context.state, full: false)
                return ["tracks": state["tracks"] ?? [], "buses": state["buses"] ?? [],
                        "fx": state["fx"] ?? [], "master": state["master"] ?? [:]]
            },
            ControlCommand(
                "mixer.get_levels",
                "The meters now (peak dB per side): tracks, FX channels and MASTER. Meaningful while playing.",
                attributes: [.needsProject]
            ) { context in
                let state = context.state
                return [
                    "playing": state.audioEngine.isPlaying,
                    "tracks": state.tracks.filter { !$0.kind.isChild }.map { ["name": $0.name, "peak": peakJSON($0.outputStereoPeak)] },
                    "fx": state.fxChannels.map { ["name": $0.name, "peak": peakJSON($0.outputStereoPeak)] },
                    "master": peakJSON(state.audioEngine.masterStereoPeak),
                ]
            },
            ControlCommand(
                "master.set_volume",
                "Sets the MASTER fader in dB (\"-inf\" for silence, at most +6).",
                properties: ["db": ControlSchema.number("Level in dB, or \"-inf\".")],
                required: ["db"],
                attributes: [.needsProject, .mutating]
            ) { context in
                guard let gain = try faderGain(context.params, "db") else { throw ControlError.missing("db") }
                context.state.audioEngine.masterVolume = gain
                return ["volumeDB": ControlUnits.decibels(context.state.audioEngine.masterVolume)]
            },
        ]
    }
}
