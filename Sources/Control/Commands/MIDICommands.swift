import Foundation

/// MIDI clips and notes (docs/AI_CONTROL_PLAN_en.md §5.6, §5.7). Positions
/// of clips and notes are timeline positions; every edit is one Undo step
/// and shows at once in an open piano roll.
@MainActor
enum MIDICommands {
    static var all: [ControlCommand] {
        clipCommands + noteCommands
    }

    static let clipSchema: [String: Any] = [
        "description": "MIDI clip ID (from midiclip.list), or its number on 'track' (from 1).",
        "anyOf": [["type": "string"], ["type": "integer"]],
    ]
    static let lengthSchema: [String: Any] = [
        "description": "Length: quarter-note beats (number, e.g. 0.5 = an eighth), a note value \"1/8\", \"1/16t\", or {\"tick\": n} (960 per quarter).",
        "anyOf": [["type": "number"], ["type": "string"], ["type": "object"]],
    ]
    static let notesSchema: [String: Any] = [
        "type": "array",
        "description": "Notes: {start (position on the timeline), length, pitch (0-127 or a name like \"C3\" = 60, \"F#2\"), velocity (1-127, default 100), channel (1-16, default 1)}.",
        "items": ["type": "object"],
    ]
    static let indicesSchema: [String: Any] = [
        "type": "array",
        "description": "Note numbers (from midi.get_notes, from 1). Default: every note in the clip.",
        "items": ["type": "integer"],
    ]

    // MARK: Units

    static func tick(_ value: Any, in state: ProjectState, field: String) throws -> Int {
        let seconds = try ControlUnits.seconds(from: value, in: state, field: field)
        return Int(ControlUnits.ticks(seconds: seconds, in: state).rounded())
    }

    static func tick(_ params: ControlParams, _ key: String, in state: ProjectState) throws -> Int? {
        try params.raw(key).map { try tick($0, in: state, field: key) }
    }

    /// A length in ticks.
    static func length(_ value: Any, field: String) throws -> Int {
        var ticks: Double?
        switch value {
        case let number as NSNumber where !ControlParams.isBool(number):
            ticks = number.doubleValue * Double(MIDITiming.ticksPerBeat)
        case let text as String:
            if let beats = Double(text) {
                ticks = beats * Double(MIDITiming.ticksPerBeat)
            } else {
                ticks = noteValue(text).map(Double.init)
            }
        case let object as [String: Any]:
            if let tick = (object["tick"] as? NSNumber)?.doubleValue { ticks = tick }
            else if let beat = (object["beat"] as? NSNumber)?.doubleValue { ticks = beat * Double(MIDITiming.ticksPerBeat) }
        default:
            break
        }
        guard let ticks, ticks.isFinite, ticks.rounded() >= 1, ticks < Double(MIDITiming.maximumTicks) else {
            throw ControlError.invalid(field, "a length: beats (number), a note value like \"1/8\" or \"1/16t\", or {\"tick\": n}")
        }
        return Int(ticks.rounded())
    }

    /// "1/8" → 480 ticks, "1/8t" → 320, "1/4." → 1440.
    static func noteValue(_ text: String) -> Int? {
        var body = text.lowercased().trimmingCharacters(in: .whitespaces)
        var factor = 1.0
        if body.hasSuffix("t") { factor = 2.0 / 3.0; body.removeLast() }
        else if body.hasSuffix(".") { factor = 1.5; body.removeLast() }
        let parts = body.split(separator: "/")
        guard parts.count == 2, let top = Double(parts[0]), let bottom = Double(parts[1]), top > 0, bottom > 0 else { return nil }
        let ticks = Double(MIDITiming.ticksPerBeat * 4) * top / bottom * factor
        return ticks >= 1 && ticks < Double(MIDITiming.maximumTicks) ? Int(ticks.rounded()) : nil
    }

    static let pitchNames = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]

    /// MyDAW's names: C3 = 60 (as the piano roll shows).
    static func pitchName(_ pitch: Int) -> String {
        "\(pitchNames[pitch % 12])\(pitch / 12 - 2)"
    }

    static func pitch(_ value: Any, field: String) throws -> UInt8 {
        if let number = value as? NSNumber, !ControlParams.isBool(number),
           number.doubleValue.rounded() == number.doubleValue, (0...127).contains(number.intValue) {
            return UInt8(number.intValue)
        }
        if let text = value as? String {
            if let number = Int(text), (0...127).contains(number) { return UInt8(number) }
            let letters: [Character: Int] = ["C": 0, "D": 2, "E": 4, "F": 5, "G": 7, "A": 9, "B": 11]
            var rest = Substring(text.trimmingCharacters(in: .whitespaces))
            if let first = rest.first?.uppercased().first, let base = letters[first] {
                rest = rest.dropFirst()
                var semitone = base
                while let mark = rest.first, mark == "#" || mark == "b" || mark == "♯" || mark == "♭" {
                    semitone += (mark == "#" || mark == "♯") ? 1 : -1
                    rest = rest.dropFirst()
                }
                if let octave = Int(rest), (-10...20).contains(octave) {
                    let pitch = (octave + 2) * 12 + semitone
                    if (0...127).contains(pitch) { return UInt8(pitch) }
                }
            }
        }
        throw ControlError.invalid(field, "a pitch 0-127 or a name like \"C3\" (= 60), \"F#2\", \"Bb1\"")
    }

    static func intIn(_ object: [String: Any], _ key: String, _ range: ClosedRange<Int>, field: String) throws -> Int? {
        guard let value = object[key], !(value is NSNull) else { return nil }
        guard let number = value as? NSNumber, !ControlParams.isBool(number),
              number.doubleValue.rounded() == number.doubleValue, range.contains(number.intValue) else {
            throw ControlError.invalid(field, "\(key) from \(range.lowerBound) to \(range.upperBound)")
        }
        return number.intValue
    }

    /// A note given as JSON, with its start on the timeline.
    struct NoteSpec {
        var startTick: Int
        var lengthTicks: Int
        var pitch: UInt8
        var velocity: UInt8
        var channel: UInt8
        var isMuted: Bool
    }

    static func noteSpecs(_ params: ControlParams, _ key: String, in state: ProjectState) throws -> [NoteSpec] {
        guard let list = try params.array(key) else { throw ControlError.missing(key) }
        return try list.enumerated().map { index, item in
            let field = "\(key)[\(index)]"
            guard let object = item as? [String: Any] else { throw ControlError.invalid(field, "an object") }
            guard let start = object["start"] else { throw ControlError.missing("\(field).start") }
            guard let lengthValue = object["length"] else { throw ControlError.missing("\(field).length") }
            guard let pitchValue = object["pitch"] else { throw ControlError.missing("\(field).pitch") }
            return NoteSpec(
                startTick: try tick(start, in: state, field: "\(field).start"),
                lengthTicks: try length(lengthValue, field: "\(field).length"),
                pitch: try pitch(pitchValue, field: "\(field).pitch"),
                velocity: UInt8(try intIn(object, "velocity", 1...127, field: field) ?? 100),
                channel: UInt8((try intIn(object, "channel", 1...16, field: field) ?? 1) - 1),
                isMuted: object["mute"] as? Bool ?? false
            )
        }
    }

    // MARK: References

    static func instrumentTrack(_ value: Any, in state: ProjectState, field: String) throws -> AudioTrack {
        let track = try ControlReferences.track(value, in: state, field: field)
        guard track.kind == .instrument else {
            throw ControlError.invalid(field, "an instrument track (\"\(track.name)\" is not one)")
        }
        return track
    }

    static func midiClip(_ params: ControlParams, _ key: String = "clip", in state: ProjectState) throws -> (track: AudioTrack, clip: MIDIClip) {
        guard let value = params.raw(key) else { throw ControlError.missing(key) }
        if let text = value as? String, let id = UUID(uuidString: text) {
            for track in state.tracks {
                if let clip = track.midiClips.first(where: { $0.id == id }) { return (track, clip) }
            }
            throw ControlError(.notFound, "No MIDI clip has ID \(text).", field: key, hint: "List them with midiclip.list.")
        }
        let number: Int
        if let n = value as? NSNumber, !ControlParams.isBool(n), n.doubleValue.rounded() == n.doubleValue {
            number = n.intValue
        } else if let text = value as? String, let n = Int(text) {
            number = n
        } else {
            throw ControlError.invalid(key, "a MIDI clip ID or a clip number with 'track'")
        }
        guard let trackValue = params.raw("track") else {
            throw ControlError.invalid(key, "a MIDI clip ID, or a number together with 'track'")
        }
        let track = try instrumentTrack(trackValue, in: state, field: "track")
        guard track.midiClips.indices.contains(number &- 1) else {
            throw ControlError(.notFound, "Track \"\(track.name)\" has no MIDI clip \(number) (it has \(track.midiClips.count)).", field: key)
        }
        return (track, track.midiClips[number - 1])
    }

    // MARK: JSON

    static func clipJSON(_ clip: MIDIClip, on track: AudioTrack, in state: ProjectState) -> [String: Any] {
        var entry = StateSerializer.midiClip(clip, index: (track.midiClips.firstIndex { $0 === clip } ?? -1) + 1, in: state)
        entry["track"] = track.name
        entry["trackID"] = track.id.uuidString
        return entry
    }

    static func noteJSON(_ note: MIDINote, index: Int, in clip: MIDIClip, state: ProjectState) -> [String: Any] {
        let start = clip.timelineTick(ofContentTick: note.startTick)
        var entry: [String: Any] = [
            "index": index + 1,
            "start": ControlUnits.positionJSON(ticks: start, in: state),
            "length": Double(note.lengthTicks) / Double(MIDITiming.ticksPerBeat),
            "lengthTicks": note.lengthTicks,
            "pitch": Int(note.pitch),
            "name": pitchName(Int(note.pitch)),
            "velocity": Int(note.velocity),
            "channel": Int(note.channel) + 1,
        ]
        if note.isMuted { entry["mute"] = true }
        let range = clip.contentOffsetTicks..<(clip.contentOffsetTicks + clip.lengthTicks)
        if !range.contains(note.startTick) { entry["hidden"] = true }
        return entry
    }

    static func notesJSON(_ clip: MIDIClip, in state: ProjectState, indices: [Int]? = nil) -> [[String: Any]] {
        let chosen = indices ?? Array(clip.notes.indices)
        return chosen.filter { clip.notes.indices.contains($0) }
            .map { noteJSON(clip.notes[$0], index: $0, in: clip, state: state) }
    }

    // MARK: Editing

    static func notRecording(_ state: ProjectState) throws {
        try ClipCommands.notRecording(state)
    }

    /// One Undo step changing `clip`'s notes: the clip grows (to whole bars)
    /// to hold the notes the edit touched, and an open piano roll follows.
    static func editNotes(_ state: ProjectState, _ clip: MIDIClip, _ change: (inout [MIDINote]) throws -> [MIDINote]) rethrows {
        state.beginClipEdit()
        var notes = clip.notes
        let touched: [MIDINote]
        do {
            touched = try change(&notes)
        } catch {
            state.endClipEdit()
            throw error
        }
        let countChanged = notes.count != clip.notes.count
        clip.notes = notes
        fit(clip, toHold: touched, tempoMap: state.tempoMap)
        state.endClipEdit()
        state.audioEngine.syncAfterClipEdit(state.tracks, fxChannels: state.fxChannels)
        if state.pianoRoll.clipID == clip.id {
            if countChanged { state.pianoRoll.selection = [] }
            state.pianoRoll.validateSelection()
        }
    }

    /// As the piano roll: widens the clip to whole bars around `notes`.
    static func fit(_ clip: MIDIClip, toHold notes: [MIDINote], tempoMap map: TempoMap) {
        guard !notes.isEmpty else { return }
        let first = notes.map { clip.timelineTick(ofContentTick: $0.startTick) }.min() ?? clip.startTick
        let last = notes.map { clip.timelineTick(ofContentTick: $0.endTick) }.max() ?? clip.endTick
        if first < clip.startTick {
            let start = map.barStart(atTick: first)
            let delta = clip.startTick - start
            clip.startTick = start
            clip.contentOffsetTicks -= delta
            clip.lengthTicks += delta
        }
        if last > clip.endTick {
            clip.lengthTicks = map.barEnd(atTick: last) - clip.startTick
        }
    }

    static func makeNote(_ spec: NoteSpec, in clip: MIDIClip) -> MIDINote {
        MIDINote(
            startTick: spec.startTick - clip.startTick + clip.contentOffsetTicks,
            lengthTicks: spec.lengthTicks,
            pitch: spec.pitch,
            velocity: spec.velocity,
            channel: spec.channel,
            isMuted: spec.isMuted
        )
    }

    /// The note numbers `indices` (1-based) or every note.
    static func noteIndices(_ params: ControlParams, in clip: MIDIClip) throws -> [Int] {
        guard let list = try params.array("indices") else { return Array(clip.notes.indices) }
        return try list.map { value in
            guard let number = value as? NSNumber, !ControlParams.isBool(number),
                  number.doubleValue.rounded() == number.doubleValue,
                  clip.notes.indices.contains(number.intValue &- 1) else {
                throw ControlError.invalid("indices", "note numbers from 1 to \(clip.notes.count)")
            }
            return number.intValue - 1
        }
    }

    /// Notes chosen by a time range (start inside it) and pitch range.
    static func filteredIndices(_ params: ControlParams, in clip: MIDIClip, state: ProjectState) throws -> [Int] {
        let start = try tick(params, "start", in: state)
        let end = try tick(params, "end", in: state)
        let low = try params.raw("pitch_min").map { Int(try pitch($0, field: "pitch_min")) } ?? 0
        let high = try params.raw("pitch_max").map { Int(try pitch($0, field: "pitch_max")) } ?? 127
        return clip.notes.indices.filter { index in
            let note = clip.notes[index]
            let at = clip.timelineTick(ofContentTick: note.startTick)
            return (start.map { at >= $0 } ?? true) && (end.map { at < $0 } ?? true)
                && Int(note.pitch) >= low && Int(note.pitch) <= high
        }
    }

    static let filterProperties: [String: Any] = [
        "start": ControlSchema.position,
        "end": ControlSchema.position,
        "pitch_min": ["description": "Lowest pitch (number or name).", "anyOf": [["type": "integer"], ["type": "string"]]],
        "pitch_max": ["description": "Highest pitch (number or name).", "anyOf": [["type": "integer"], ["type": "string"]]],
    ]

    // MARK: midiclip.*

    static var clipCommands: [ControlCommand] {
        [
            ControlCommand(
                "midiclip.list",
                "The MIDI clips of an instrument track (or of every one): ID, number, start / end, length, mute, note count.",
                properties: ["track": ControlSchema.track],
                attributes: [.needsProject]
            ) { context in
                let state = context.state
                let tracks = try context.params.raw("track").map { [try instrumentTrack($0, in: state, field: "track")] }
                    ?? state.tracks.filter { $0.kind == .instrument }
                return ["tracks": tracks.map { track in
                    ["track": track.name, "trackID": track.id.uuidString,
                     "clips": track.midiClips.map { clipJSON($0, on: track, in: state) }]
                }]
            },
            ControlCommand(
                "midiclip.create",
                "Creates a MIDI clip on an instrument track, optionally with notes (timeline positions). Default length: 1 bar, or enough whole bars for the notes. Returns the clip.",
                properties: [
                    "track": ControlSchema.track,
                    "at": ControlSchema.position,
                    "length": lengthSchema,
                    "bars": ControlSchema.integer("Length in bars (instead of 'length')."),
                    "notes": notesSchema,
                ],
                required: ["track", "at"],
                attributes: [.needsProject, .mutating, .core]
            ) { context in
                let state = context.state
                let params = context.params
                try notRecording(state)
                let track = try instrumentTrack(params.raw("track")!, in: state, field: "track")
                guard let start = try tick(params, "at", in: state) else { throw ControlError.missing("at") }
                var lengthTicks = state.tempoMap.meter(atTick: start).ticksPerBar
                if let bars = try params.int("bars") {
                    guard bars >= 1, bars <= 10_000 else { throw ControlError.invalid("bars", "from 1") }
                    // The same place that many bars on.
                    lengthTicks = Int(state.tempoMap.ticks(Double(start), movedByBars: bars)) - start
                } else if let value = params.raw("length") {
                    lengthTicks = max(ProjectState.minimumMIDIClipTicks, try length(value, field: "length"))
                }
                let specs = params.has("notes") ? try noteSpecs(params, "notes", in: state) : []
                for (index, spec) in specs.enumerated() where spec.startTick < start {
                    throw ControlError.invalid("notes[\(index)].start", "at or after the clip's start")
                }
                let clip = MIDIClip(startTick: start, lengthTicks: lengthTicks)
                state.beginClipEdit()
                track.restoreMIDIClip(clip)
                if !specs.isEmpty {
                    let notes = specs.map { makeNote($0, in: clip) }
                    clip.notes = notes
                    fit(clip, toHold: notes, tempoMap: state.tempoMap)
                }
                state.endClipEdit()
                state.audioEngine.syncAfterClipEdit(state.tracks, fxChannels: state.fxChannels)
                return clipJSON(clip, on: track, in: state)
            },
            ControlCommand(
                "midiclip.move",
                "Moves a MIDI clip (with its notes) to a position and/or to another instrument track.",
                properties: ["clip": clipSchema, "track": ControlSchema.track, "to": ControlSchema.position,
                             "to_track": ControlSchema.string("Destination instrument track (ID, number or name).")],
                required: ["clip"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                try notRecording(state)
                var (track, clip) = try midiClip(context.params, in: state)
                let to = try tick(context.params, "to", in: state)
                let destination = try context.params.raw("to_track").map { try instrumentTrack($0, in: state, field: "to_track") }
                guard to != nil || destination != nil else { throw ControlError.missing("to") }
                ClipCommands.edit(state) {
                    if let destination, destination !== track {
                        track.removeMIDIClip(id: clip.id)
                        destination.restoreMIDIClip(clip)
                        track = destination
                    }
                    if let to { clip.startTick = max(0, to) }
                }
                return clipJSON(clip, on: track, in: state)
            },
            ControlCommand(
                "midiclip.trim",
                "Moves a MIDI clip's start and/or end edge; the notes stay where they are (notes outside are hidden, not deleted).",
                properties: ["clip": clipSchema, "track": ControlSchema.track,
                             "start": ControlSchema.position, "end": ControlSchema.position],
                required: ["clip"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                try notRecording(state)
                let (track, clip) = try midiClip(context.params, in: state)
                let start = try tick(context.params, "start", in: state)
                let end = try tick(context.params, "end", in: state)
                let newStart = start ?? clip.startTick
                let newEnd = end ?? clip.endTick
                guard newEnd - newStart >= ProjectState.minimumMIDIClipTicks else {
                    throw ControlError.invalid("end", "at least a sixteenth note after the start")
                }
                ClipCommands.edit(state) {
                    if let start { state.trimMIDIClipStart(clip, to: start) }
                    if end != nil { state.trimMIDIClipEnd(clip, to: newEnd) }
                }
                return clipJSON(clip, on: track, in: state)
            },
            ControlCommand(
                "midiclip.split",
                "Splits a MIDI clip at one or more positions inside it. Returns the pieces.",
                properties: [
                    "clip": clipSchema, "track": ControlSchema.track,
                    "at": ["description": "A position or a list of positions.",
                           "anyOf": [["type": "string"], ["type": "number"], ["type": "object"], ["type": "array"]]],
                ],
                required: ["clip", "at"],
                attributes: [.needsProject, .mutating, .stoppedOnly]
            ) { context in
                let state = context.state
                let (track, clip) = try midiClip(context.params, in: state)
                let ticks = try ClipCommands.positions(context.params, "at", in: state)
                    .map { Int(ControlUnits.ticks(seconds: $0, in: state).rounded()) }
                let minimum = ProjectState.minimumMIDIClipTicks
                for tick in ticks where !(tick - clip.startTick >= minimum && clip.endTick - tick >= minimum) {
                    throw ControlError.invalid("at", "inside the clip, at least a sixteenth note from each edge")
                }
                var pieces = [clip]
                ClipCommands.edit(state) {
                    for tick in Set(ticks).sorted(by: >) {
                        let right = clip.duplicate(at: tick)
                        right.contentOffsetTicks = clip.contentOffsetTicks + (tick - clip.startTick)
                        right.lengthTicks = clip.endTick - tick
                        clip.lengthTicks = tick - clip.startTick
                        track.insertMIDIClip(right, above: clip.id)
                        pieces.append(right)
                    }
                }
                return ["pieces": pieces.sorted { $0.startTick < $1.startTick }.map { clipJSON($0, on: track, in: state) }]
            },
            ControlCommand(
                "midiclip.delete",
                "Removes a MIDI clip with its notes (Undo brings it back).",
                properties: ["clip": clipSchema, "track": ControlSchema.track],
                required: ["clip"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                try notRecording(state)
                let (track, clip) = try midiClip(context.params, in: state)
                ClipCommands.edit(state) { track.removeMIDIClip(id: clip.id) }
                if state.pianoRoll.clipID == clip.id { state.pianoRoll.selection = [] }
                return ["deleted": clip.id.uuidString, "track": track.name]
            },
            ControlCommand(
                "midiclip.duplicate",
                "Copies a MIDI clip to a position (default: right after it) and optionally another instrument track. Returns the copy.",
                properties: ["clip": clipSchema, "track": ControlSchema.track, "at": ControlSchema.position,
                             "to_track": ControlSchema.string("Destination instrument track (ID, number or name).")],
                required: ["clip"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                try notRecording(state)
                let (track, clip) = try midiClip(context.params, in: state)
                let at = try tick(context.params, "at", in: state) ?? clip.endTick
                let destination = try context.params.raw("to_track").map { try instrumentTrack($0, in: state, field: "to_track") } ?? track
                let copy = ClipCommands.edit(state) { () -> MIDIClip in
                    let copy = clip.duplicate(at: at)
                    destination.restoreMIDIClip(copy)
                    return copy
                }
                return clipJSON(copy, on: destination, in: state)
            },
            ControlCommand(
                "midiclip.set_mute",
                "Mutes or unmutes a MIDI clip.",
                properties: ["clip": clipSchema, "track": ControlSchema.track, "value": ControlSchema.boolean("Muted.")],
                required: ["clip", "value"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                try notRecording(state)
                let (track, clip) = try midiClip(context.params, in: state)
                let mute = try TrackCommands.requiredBool(context.params, "value")
                ClipCommands.edit(state) { clip.isMuted = mute }
                return clipJSON(clip, on: track, in: state)
            },
            ControlCommand(
                "midiclip.import_smf",
                "Reads a Standard MIDI File (.mid) into one MIDI clip on an instrument track. By default all the file's parts go into the clip at the file's own positions; 'at' moves the clip's first bar there; 'file_track' takes one part only (from 1). The project's tempo and time signature stay unless use_tempo / use_meter is true. Returns the clip.",
                properties: [
                    "path": ControlSchema.string("Absolute path of the .mid file."),
                    "track": ControlSchema.track,
                    "at": ControlSchema.position,
                    "file_track": ControlSchema.integer("Only this part of the file (from 1, as the result's 'parts' lists them)."),
                    "use_tempo": ControlSchema.boolean("Replace all tempos of the project with the file's (with 'at': only its first)."),
                    "use_meter": ControlSchema.boolean("Replace all time signatures of the project with the file's (with 'at': only its first)."),
                ],
                required: ["path", "track"],
                attributes: [.needsProject, .mutating, .stoppedOnly, .core]
            ) { context in
                let state = context.state
                let params = context.params
                let path = (try params.requiredString("path") as NSString).expandingTildeInPath
                guard FileManager.default.fileExists(atPath: path) else {
                    throw ControlError(.notFound, "No file at \(path).", field: "path")
                }
                let track = try instrumentTrack(params.raw("track")!, in: state, field: "track")
                let file: StandardMIDIFile
                do {
                    file = try StandardMIDIFile(contentsOf: URL(fileURLWithPath: path))
                } catch {
                    throw ControlError(.invalidParams, "Could not read the MIDI file: \(error.localizedDescription)", field: "path")
                }
                var parts = file.tracks.filter { !$0.isEmpty }
                guard !parts.isEmpty else { throw ControlError(.invalidParams, "The MIDI file has no notes.", field: "path") }
                let partList = parts.enumerated().map { index, part in
                    ["number": index + 1, "name": part.name ?? "", "notes": part.notes.count] as [String: Any]
                }
                if let number = try params.int("file_track") {
                    guard parts.indices.contains(number &- 1) else {
                        throw ControlError(.notFound, "The file has \(parts.count) parts.", field: "file_track", data: ["parts": partList])
                    }
                    parts = [parts[number - 1]]
                }
                let at = try tick(params, "at", in: state)
                var tempos = try params.bool("use_tempo") == true && !file.tempos.isEmpty ? file.tempos : nil
                var meters = try params.bool("use_meter") == true && !file.selectableMeters.isEmpty ? file.selectableMeters : nil
                if at != nil {
                    // Moved, the file's changes would be at the wrong bars.
                    tempos = tempos.map { [$0[0]] }
                    meters = meters.map { [$0[0]] }
                }
                if tempos != nil || meters != nil {
                    let takenBack = state.takenBackEditCount
                    state.adopt(tempos: tempos, meters: meters)
                    // Not the clip alone, at another tempo than asked for.
                    try CommandRegistry.failIfTakenBack(state, since: takenBack)
                }
                let map = state.tempoMap
                let first = parts.compactMap(\.firstTick).min() ?? 0
                let last = parts.compactMap(\.lastTick).max() ?? first
                let firstBar = map.bar(atTick: first)
                let fileStart = firstBar.startTick
                let fileEnd = max(firstBar.endTick, map.barEnd(atTick: last))
                let clipStart = at ?? fileStart
                let notes = parts.flatMap(\.notes).map { note -> MIDINote in
                    var note = note
                    note.startTick -= fileStart
                    return note
                }.sorted { ($0.startTick, $0.pitch) < ($1.startTick, $1.pitch) }
                let events = parts.flatMap(\.events).map { event -> MIDIChannelEvent in
                    var event = event
                    event.tick -= fileStart
                    return event
                }.sorted { $0.tick < $1.tick }
                let clip = MIDIClip(startTick: max(0, clipStart), lengthTicks: fileEnd - fileStart, notes: notes, events: events)
                ClipCommands.edit(state) { track.restoreMIDIClip(clip) }
                var result = clipJSON(clip, on: track, in: state)
                result["parts"] = partList
                result["bpm"] = state.tempoMap.startBPM
                if let tempo = file.tempo { result["fileTempo"] = tempo }
                if let meter = file.meter { result["fileMeter"] = meter.text }
                result["fileTempoCount"] = file.tempos.count
                result["fileMeterCount"] = file.meters.count
                return result
            },
        ]
    }

    // MARK: midi.*

    static func clipProperties(_ extra: [String: Any]) -> [String: Any] {
        extra.merging(["clip": clipSchema, "track": ControlSchema.track]) { first, _ in first }
    }

    static var noteCommands: [ControlCommand] {
        [
            ControlCommand(
                "midi.get_notes",
                "A MIDI clip's notes: number, start (timeline position), length (beats and ticks), pitch and name (C3 = 60), velocity, channel. Filter by a time range (note starts) and pitch range.",
                properties: clipProperties(filterProperties),
                required: ["clip"],
                attributes: [.needsProject, .core]
            ) { context in
                let state = context.state
                let (track, clip) = try midiClip(context.params, in: state)
                let indices = try filteredIndices(context.params, in: clip, state: state)
                return ["clip": clipJSON(clip, on: track, in: state),
                        "notes": notesJSON(clip, in: state, indices: indices)]
            },
            ControlCommand(
                "midi.add_notes",
                "Adds notes (timeline positions). Give 'clip', or 'track' alone: the notes then go into the track's clip under the first note, or a new clip (whole bars) when there is none. The clip grows to hold the notes. Returns the clip and the notes added.",
                properties: clipProperties(["notes": notesSchema]),
                required: ["notes"],
                attributes: [.needsProject, .mutating, .core]
            ) { context in
                let state = context.state
                let params = context.params
                try notRecording(state)
                let specs = try noteSpecs(params, "notes", in: state)
                guard let firstStart = specs.map(\.startTick).min() else { throw ControlError.invalid("notes", "at least one note") }
                var target: (track: AudioTrack, clip: MIDIClip)
                if params.has("clip") {
                    target = try midiClip(params, in: state)
                } else {
                    guard let trackValue = params.raw("track") else { throw ControlError.missing("clip") }
                    let track = try instrumentTrack(trackValue, in: state, field: "track")
                    if let existing = track.midiClips.last(where: { firstStart >= $0.startTick && firstStart < $0.endTick }) {
                        target = (track, existing)
                    } else {
                        let bar = state.tempoMap.bar(atTick: firstStart)
                        let clip = MIDIClip(startTick: bar.startTick, lengthTicks: bar.meter.ticksPerBar)
                        state.beginClipEdit()
                        track.restoreMIDIClip(clip)
                        target = (track, clip)
                    }
                }
                let clip = target.clip
                let before = clip.notes.count
                editNotes(state, clip) { notes in
                    let added = specs.map { makeNote($0, in: clip) }
                    notes.append(contentsOf: added)
                    return added
                }
                return ["clip": clipJSON(clip, on: target.track, in: state),
                        "added": notesJSON(clip, in: state, indices: Array(before..<clip.notes.count))]
            },
            ControlCommand(
                "midi.set_notes",
                "Replaces the notes starting inside a time range (default: the whole clip) with the given ones (an empty list clears the range).",
                properties: clipProperties(["notes": notesSchema, "start": ControlSchema.position, "end": ControlSchema.position]),
                required: ["clip", "notes"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                let params = context.params
                try notRecording(state)
                let (track, clip) = try midiClip(params, in: state)
                let specs = try noteSpecs(params, "notes", in: state)
                let start = try tick(params, "start", in: state)
                let end = try tick(params, "end", in: state)
                let replaced = clip.notes.indices.filter { index in
                    let at = clip.timelineTick(ofContentTick: clip.notes[index].startTick)
                    return (start.map { at >= $0 } ?? true) && (end.map { at < $0 } ?? true)
                }
                editNotes(state, clip) { notes in
                    let removed = Set(replaced)
                    notes = notes.enumerated().filter { !removed.contains($0.offset) }.map(\.element)
                    let added = specs.map { makeNote($0, in: clip) }
                    notes.append(contentsOf: added)
                    notes.sort { ($0.startTick, $0.pitch) < ($1.startTick, $1.pitch) }
                    return added
                }
                return ["clip": clipJSON(clip, on: track, in: state), "removed": replaced.count, "added": specs.count]
            },
            ControlCommand(
                "midi.edit_notes",
                "Changes notes by number: start, length, pitch, velocity, channel, mute. Each item is {index, …the fields to change}.",
                properties: clipProperties(["notes": ["type": "array", "items": ["type": "object"],
                                                      "description": "{index (from 1), start?, length?, pitch?, velocity?, channel?, mute?}"]]),
                required: ["clip", "notes"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                let params = context.params
                try notRecording(state)
                let (track, clip) = try midiClip(params, in: state)
                guard let list = try params.array("notes") else { throw ControlError.missing("notes") }
                var changes: [(Int, [String: Any])] = []
                for (position, item) in list.enumerated() {
                    guard let object = item as? [String: Any],
                          let index = try intIn(object, "index", 1...max(1, clip.notes.count), field: "notes[\(position)]"),
                          clip.notes.indices.contains(index &- 1) else {
                        throw ControlError.invalid("notes[\(position)].index", "a note number from 1 to \(clip.notes.count)")
                    }
                    changes.append((index - 1, object))
                }
                var edited: [Int] = []
                try editNotes(state, clip) { notes in
                    var touched: [MIDINote] = []
                    for (index, object) in changes {
                        let field = "notes[\(index + 1)]"
                        var note = notes[index]
                        if let value = object["start"] {
                            let start = try tick(value, in: state, field: "\(field).start")
                            note.startTick = max(0, start - clip.startTick + clip.contentOffsetTicks)
                        }
                        if let value = object["length"] { note.lengthTicks = try length(value, field: "\(field).length") }
                        if let value = object["pitch"] { note.pitch = try pitch(value, field: "\(field).pitch") }
                        if let velocity = try intIn(object, "velocity", 1...127, field: field) { note.velocity = UInt8(velocity) }
                        if let channel = try intIn(object, "channel", 1...16, field: field) { note.channel = UInt8(channel - 1) }
                        if let mute = object["mute"] as? Bool { note.isMuted = mute }
                        notes[index] = note
                        touched.append(note)
                        edited.append(index)
                    }
                    return touched
                }
                return ["clip": clipJSON(clip, on: track, in: state), "notes": notesJSON(clip, in: state, indices: edited)]
            },
            ControlCommand(
                "midi.delete_notes",
                "Deletes notes by number ('indices'), or those matching a time range / pitch range. With neither, 'all': true deletes every note.",
                properties: clipProperties(filterProperties.merging(["indices": indicesSchema,
                                                                     "all": ControlSchema.boolean("Delete every note.")]) { a, _ in a }),
                required: ["clip"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                let params = context.params
                try notRecording(state)
                let (track, clip) = try midiClip(params, in: state)
                let hasFilter = ["start", "end", "pitch_min", "pitch_max"].contains { params.has($0) }
                let targets: [Int]
                if params.has("indices") {
                    targets = try noteIndices(params, in: clip)
                } else if hasFilter {
                    targets = try filteredIndices(params, in: clip, state: state)
                } else if try params.bool("all") == true {
                    targets = Array(clip.notes.indices)
                } else {
                    throw ControlError.invalid("indices", "given, or a range, or all: true")
                }
                let removed = Set(targets)
                editNotes(state, clip) { notes in
                    notes = notes.enumerated().filter { !removed.contains($0.offset) }.map(\.element)
                    return []
                }
                return ["clip": clipJSON(clip, on: track, in: state), "deleted": removed.count]
            },
            ControlCommand(
                "midi.transpose",
                "Moves notes up or down by semitones (all notes, or 'indices'). Notes stop at 0 and 127.",
                properties: clipProperties(["semitones": ControlSchema.integer("Semitones, e.g. 12 or -5."), "indices": indicesSchema]),
                required: ["clip", "semitones"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                try notRecording(state)
                let (track, clip) = try midiClip(context.params, in: state)
                guard let semitones = try context.params.int("semitones"), abs(semitones) <= 127 else {
                    throw ControlError.invalid("semitones", "a whole number from -127 to 127")
                }
                let targets = try noteIndices(context.params, in: clip)
                editNotes(state, clip) { notes in
                    for index in targets {
                        notes[index].pitch = UInt8(max(0, min(127, Int(notes[index].pitch) + semitones)))
                    }
                    return []
                }
                return ["clip": clipJSON(clip, on: track, in: state), "notes": notesJSON(clip, in: state, indices: targets)]
            },
            ControlCommand(
                "midi.quantize",
                "Moves note starts (and optionally ends) toward a grid, as the piano roll's Quantize: grid \"1/16\", \"1/8t\"…, strength 0-100 %, keep_length keeps each note's length, swing 0-50 % delays every second grid line (0 straight, 33 triplet feel, 50 dotted).",
                properties: clipProperties([
                    "grid": ControlSchema.string("Grid note value, e.g. \"1/16\", \"1/8\", \"1/8t\"."),
                    "strength": ControlSchema.number("Percent of the way to the grid (default 100)."),
                    "swing": ControlSchema.integer("How late every second grid line falls, in percent of a grid step: 0 (straight, default) to 50 (dotted); 33 is a triplet feel. Not with a triplet or dotted grid."),
                    "start": ControlSchema.boolean("Quantize starts (default true)."),
                    "end": ControlSchema.boolean("Quantize ends (default false)."),
                    "keep_length": ControlSchema.boolean("Keep each note's length (default false)."),
                    "indices": indicesSchema,
                ]),
                required: ["clip", "grid"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                let params = context.params
                try notRecording(state)
                let (track, clip) = try midiClip(params, in: state)
                let grid = try params.requiredString("grid")
                guard let step = noteValue(grid) else {
                    throw ControlError.invalid("grid", "a note value like \"1/16\" or \"1/8t\"")
                }
                let swing = try params.int("swing") ?? 0
                guard PianoRollController.quantizeSwingRange.contains(swing) else { throw ControlError.invalid("swing", "from 0 to 50") }
                if swing > 0, grid.lowercased().contains("t") || grid.contains(".") {
                    throw ControlError.invalid("swing", "0 with a triplet or dotted grid")
                }
                let map = state.tempoMap
                let strength = (try params.double("strength") ?? 100) / 100
                guard (0...1).contains(strength) else { throw ControlError.invalid("strength", "from 0 to 100") }
                let doStart = try params.bool("start") ?? true
                let doEnd = try params.bool("end") ?? false
                let keepLength = try params.bool("keep_length") ?? false
                let targets = try noteIndices(params, in: clip)
                let toward = { (tick: Int) -> Int in
                    let nearest = map.gridLine(nearestToTick: tick, step: step, swing: swing)
                    return tick + Int((Double(nearest - tick) * strength).rounded())
                }
                editNotes(state, clip) { notes in
                    for index in targets {
                        let start = clip.timelineTick(ofContentTick: notes[index].startTick)
                        let end = start + notes[index].lengthTicks
                        var newStart = start, newEnd = end
                        if keepLength {
                            newStart = toward(start)
                            newEnd = newStart + notes[index].lengthTicks
                        } else {
                            if doStart { newStart = toward(start) }
                            if doEnd { newEnd = toward(end) }
                            if newEnd <= newStart { newEnd = newStart + max(1, Int(Double(step) * strength)) }
                        }
                        notes[index].startTick += newStart - start
                        notes[index].lengthTicks = newEnd - newStart
                    }
                    return []
                }
                return ["clip": clipJSON(clip, on: track, in: state), "notes": notesJSON(clip, in: state, indices: targets)]
            },
            ControlCommand(
                "midi.set_velocity",
                "Changes velocities: 'fixed' (1-127), or 'scale_percent' then 'offset' (results kept within 1-127).",
                properties: clipProperties([
                    "fixed": ControlSchema.integer("Every note to this velocity."),
                    "scale_percent": ControlSchema.number("Multiply by this percent."),
                    "offset": ControlSchema.integer("Add this (may be negative)."),
                    "indices": indicesSchema,
                ]),
                required: ["clip"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                let params = context.params
                try notRecording(state)
                let (track, clip) = try midiClip(params, in: state)
                let fixed = try params.int("fixed")
                if let fixed, !(1...127).contains(fixed) { throw ControlError.invalid("fixed", "from 1 to 127") }
                let scale = (try params.double("scale_percent") ?? 100) / 100
                let offset = try params.int("offset") ?? 0
                guard fixed != nil || params.has("scale_percent") || params.has("offset") else {
                    throw ControlError.invalid("fixed", "given, or scale_percent / offset")
                }
                let targets = try noteIndices(params, in: clip)
                editNotes(state, clip) { notes in
                    for index in targets {
                        let value = fixed.map(Double.init) ?? (Double(notes[index].velocity) * scale + Double(offset))
                        notes[index].velocity = UInt8(max(1, min(127, Int(saturating: value.rounded()))))
                    }
                    return []
                }
                return ["clip": clipJSON(clip, on: track, in: state), "notes": notesJSON(clip, in: state, indices: targets)]
            },
            ControlCommand(
                "midi.set_length",
                "Sets every chosen note to a 'fixed' length, and/or 'remove_overlaps' (a note running into the next of the same pitch ends where it starts).",
                properties: clipProperties([
                    "fixed": lengthSchema,
                    "remove_overlaps": ControlSchema.boolean("Remove overlaps of same-pitch notes."),
                    "indices": indicesSchema,
                ]),
                required: ["clip"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                let params = context.params
                try notRecording(state)
                let (track, clip) = try midiClip(params, in: state)
                let fixed = try params.raw("fixed").map { try length($0, field: "fixed") }
                let removeOverlaps = try params.bool("remove_overlaps") ?? false
                guard fixed != nil || removeOverlaps else { throw ControlError.invalid("fixed", "given, or remove_overlaps: true") }
                let targets = try noteIndices(params, in: clip)
                editNotes(state, clip) { notes in
                    var touched: [MIDINote] = []
                    if let fixed {
                        for index in targets {
                            notes[index].lengthTicks = fixed
                            touched.append(notes[index])
                        }
                    }
                    if removeOverlaps {
                        let fixes = MIDINote.overlapFixes(notes)
                        for (index, length) in fixes.lengths { notes[index].lengthTicks = max(1, length) }
                        notes = notes.enumerated().filter { !fixes.removed.contains($0.offset) }.map(\.element)
                    }
                    return touched
                }
                return ["clip": clipJSON(clip, on: track, in: state)]
            },
            ControlCommand(
                "midi.drum_map",
                "The drum map of an instrument track's instrument (drum instruments with a map): drums and the note numbers of their hits. Empty when there is none.",
                properties: ["track": ControlSchema.track],
                required: ["track"],
                attributes: [.needsProject]
            ) { context in
                let state = context.state
                let track = try instrumentTrack(context.params.raw("track")!, in: state, field: "track")
                guard let instrument = track.instrument,
                      let map = DrumMap.map(subtype: instrument.componentSubType, manufacturer: instrument.componentManufacturer) else {
                    return ["track": track.name, "drums": [Any]()]
                }
                return ["track": track.name, "drums": map.drums.map { drum in
                    ["name": drum.name, "hits": drum.hits.map { ["note": $0.note, "name": $0.name, "noteName": pitchName($0.note)] }]
                }]
            },
        ]
    }
}
