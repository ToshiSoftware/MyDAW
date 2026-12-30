import Foundation

/// The chord track (one per project, under the ruler) and its chords.
/// Chord edits are Undo steps; adding or removing the track is not undone,
/// as with tracks.
@MainActor
enum ChordCommands {
    private static let chordRef: [String: Any] = [
        "description": "Chord: its ID, or its number in time order (1-based).",
        "anyOf": [["type": "string"], ["type": "integer"]],
    ]
    private static let length: [String: Any] = [
        "description": "Length: quarter-note beats (number), a note value such as \"1/2\" or \"1/4.\", or {\"tick\": n}. Default: one bar.",
        "anyOf": [["type": "string"], ["type": "number"], ["type": "object"]],
    ]

    static var all: [ControlCommand] {
        [
            ControlCommand(
                "chordtrack.add",
                "Adds the chord track under the ruler (one per project; nothing happens when there is one).",
                properties: [:],
                attributes: [.needsProject, .mutating]
            ) { context in
                context.state.addChordTrack()
                return list(context.state)
            },
            ControlCommand(
                "chordtrack.remove",
                "Removes the chord track and all its chords.",
                properties: [:],
                attributes: [.needsProject, .mutating, .destructive],
                confirmation: { context in
                    let count = context.state.chordTrack?.chords.count ?? 0
                    return "Removing the chord track deletes its \(count) chord(s). This cannot be undone."
                }
            ) { context in
                guard context.state.chordTrack != nil else { throw noTrack }
                context.state.removeChordTrack()
                return ["removed": true]
            },
            ControlCommand(
                "chord.list",
                "Lists the chords in time order: number, ID, name, start, length in quarter-note beats and end.",
                properties: [:],
                attributes: [.needsProject, .core]
            ) { context in
                list(context.state)
            },
            ControlCommand(
                "chord.add",
                "Writes chord names on the chord track (added first if there is none). Give one chord (at, name, length) or several in 'chords'. A chord takes its span: chords it covers are removed and chords it overlaps are shortened. All of it is one Undo step.",
                properties: [
                    "at": ControlSchema.position,
                    "name": ControlSchema.string("Chord name, e.g. \"Am7\", \"G/B\"."),
                    "length": length,
                    "chords": [
                        "type": "array",
                        "description": "Several chords: [{\"at\": \"1:1:0\", \"name\": \"C\", \"length\": 4}, …].",
                        "items": ["type": "object"],
                    ] as [String: Any],
                ],
                attributes: [.needsProject, .mutating, .core]
            ) { context in
                let state = context.state
                var specs: [[String: Any]] = []
                if let array = try context.params.array("chords") {
                    specs = try array.enumerated().map { index, item in
                        guard let object = item as? [String: Any] else { throw ControlError.invalid("chords[\(index)]", "an object") }
                        return object
                    }
                } else {
                    specs = [context.params.values]
                }
                guard !specs.isEmpty else { throw ControlError.missing("chords") }
                // Checked before anything changes.
                let parsed = try specs.enumerated().map { index, spec -> (Double, Double, String) in
                    let field = specs.count > 1 || context.params.values["chords"] != nil ? "chords[\(index)]." : ""
                    let params = ControlParams(spec)
                    guard let atValue = params.raw("at") else { throw ControlError.missing(field + "at") }
                    let start = try beat(atValue, in: state, field: field + "at")
                    guard let name = try params.string("name")?.trimmingCharacters(in: .whitespaces), !name.isEmpty else {
                        throw ControlError.missing(field + "name")
                    }
                    let lengthBeats = try params.raw("length").map {
                        Double(try MIDICommands.length($0, field: field + "length")) / Double(MIDITiming.ticksPerBeat)
                    } ?? state.tempoMap.meter(atTick: Int(saturating: start * Double(MIDITiming.ticksPerBeat))).quarterNotesPerBar
                    guard lengthBeats > 0 else { throw ControlError.invalid(field + "length", "longer than 0") }
                    return (start, lengthBeats, name)
                }
                state.addChordTrack()
                edit(state) {
                    for (start, lengthBeats, name) in parsed {
                        state.placeChord(startBeat: start, lengthBeats: lengthBeats, name: name)
                    }
                }
                return list(state)
            },
            ControlCommand(
                "chord.set",
                "Changes a chord's name, start and / or length. A chord moved over others takes its span (they are removed or shortened).",
                properties: [
                    "chord": chordRef,
                    "name": ControlSchema.string("New chord name."),
                    "at": ControlSchema.position,
                    "length": length,
                ],
                required: ["chord"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                guard let chordTrack = state.chordTrack else { throw noTrack }
                var chord = try find(context.params.raw("chord")!, in: chordTrack)
                if let name = try context.params.string("name")?.trimmingCharacters(in: .whitespaces) {
                    guard !name.isEmpty else { throw ControlError.invalid("name", "not empty") }
                    chord.name = name
                }
                if let atValue = context.params.raw("at") {
                    chord.startBeat = try beat(atValue, in: state, field: "at")
                }
                if let lengthValue = context.params.raw("length") {
                    chord.lengthBeats = Double(try MIDICommands.length(lengthValue, field: "length")) / Double(MIDITiming.ticksPerBeat)
                    guard chord.lengthBeats > 0 else { throw ControlError.invalid("length", "longer than 0") }
                }
                edit(state) {
                    chordTrack.chords = state.clearedChords(chordTrack.chords, for: chord) + [chord]
                    chordTrack.chords.sort { $0.startBeat < $1.startBeat }
                }
                return list(state)
            },
            ControlCommand(
                "chord.delete",
                "Deletes chords (an Undo step). Give 'chord' for one, 'chords' for several, or 'all': true.",
                properties: [
                    "chord": chordRef,
                    "chords": ["type": "array", "description": "Chord IDs or numbers.", "items": chordRef] as [String: Any],
                    "all": ControlSchema.boolean("Every chord."),
                ],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                guard let chordTrack = state.chordTrack else { throw noTrack }
                var ids = Set<UUID>()
                if try context.params.bool("all") == true {
                    ids = Set(chordTrack.chords.map(\.id))
                } else {
                    var refs: [Any] = try context.params.array("chords") ?? []
                    if let one = context.params.raw("chord") { refs.append(one) }
                    guard !refs.isEmpty else { throw ControlError.missing("chord") }
                    ids = Set(try refs.map { try find($0, in: chordTrack).id })
                }
                state.deleteChords(ids: ids)
                return list(state)
            },
        ]
    }

    private static var noTrack: ControlError {
        ControlError(.notFound, "The project has no chord track.", hint: "Add one with chordtrack.add or chord.add.")
    }

    /// A position as quarter-note beats.
    private static func beat(_ value: Any, in state: ProjectState, field: String) throws -> Double {
        let seconds = try ControlUnits.seconds(from: value, in: state, field: field)
        return max(0, ControlUnits.ticks(seconds: seconds, in: state) / Double(MIDITiming.ticksPerBeat))
    }

    private static func find(_ value: Any, in chordTrack: ChordTrack) throws -> ChordEvent {
        if let number = value as? NSNumber, !ControlParams.isBool(number) {
            let index = number.intValue
            guard chordTrack.chords.indices.contains(index &- 1) else {
                throw ControlError(.notFound, "There is no chord number \(index) (the track has \(chordTrack.chords.count)).", field: "chord")
            }
            return chordTrack.chords[index - 1]
        }
        if let text = value as? String {
            if let id = UUID(uuidString: text), let chord = chordTrack.chord(withID: id) { return chord }
            if let index = Int(text), chordTrack.chords.indices.contains(index &- 1) { return chordTrack.chords[index - 1] }
        }
        throw ControlError(.notFound, "No chord matches \(value).", field: "chord")
    }

    /// One Undo step for everything `body` changes.
    private static func edit(_ state: ProjectState, _ body: () -> Void) {
        state.beginClipEdit()
        state.clipEditHoldDepth += 1
        body()
        state.clipEditHoldDepth -= 1
        state.endClipEdit()
    }

    static func chordsJSON(_ state: ProjectState) -> [[String: Any]] {
        guard let chordTrack = state.chordTrack else { return [] }
        return chordTrack.chords.enumerated().map { index, chord in
            [
                "number": index + 1,
                "id": chord.id.uuidString,
                "name": chord.name,
                "start": ControlUnits.positionJSON(ticks: Int(saturating: (chord.startBeat * Double(MIDITiming.ticksPerBeat)).rounded()), in: state),
                "lengthBeats": (chord.lengthBeats * 1000).rounded() / 1000,
                "end": ControlUnits.positionJSON(ticks: Int(saturating: (chord.endBeat * Double(MIDITiming.ticksPerBeat)).rounded()), in: state),
            ]
        }
    }

    private static func list(_ state: ProjectState) -> [String: Any] {
        ["chordTrack": state.chordTrack != nil, "chords": chordsJSON(state)]
    }
}
