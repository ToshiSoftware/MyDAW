import Foundation

/// Tempo, meter, song range, punch, metronome and recording options
/// (docs/AI_CONTROL_PLAN_en.md §5.1, §5.2). Not in Undo, as in the UI.
@MainActor
enum SettingsCommands {
    // MARK: Tempo map

    static var audioSchema: [String: Any] {
        ControlSchema.string("What audio clips that do not follow the tempo (clip.set_follow_tempo false) do when it changes: stay in place or move with the bars. Default: the project's setting (move, unless changed). All others keep their bars and are stretched to the new tempo.", enum: ["stay", "move"])
    }

    static func audioMoves(_ params: ControlParams, in state: ProjectState) throws -> Bool {
        switch try params.string("audio") {
        case nil: return state.audioFollowsTempo
        case "stay": return false
        case "move": return true
        default: throw ControlError.invalid("audio", "\"stay\" or \"move\"")
        }
    }

    static func stopped(_ state: ProjectState) throws {
        guard state.canEditTempoMap else {
            throw ControlError(.engineRunning, "Only possible while the transport is stopped.", hint: "Stop first (transport.stop).")
        }
    }

    static func tempoMapJSON(_ state: ProjectState) -> [String: Any] {
        let map = state.tempoMap
        return [
            "bpm": map.startBPM,
            "meter": map.startMeter.text,
            "tempos": map.tempos.enumerated().map { index, point in
                [
                    "at": ControlUnits.positionJSON(ticks: point.tick, in: state),
                    "bpm": point.bpm,
                    "gradual": point.isGradual && index + 1 < map.tempos.count,
                ] as [String: Any]
            },
            "meters": map.meters.map { ["bar": $0.bar + 1, "meter": $0.meter.text] as [String: Any] },
        ]
    }

    static var all: [ControlCommand] {
        [
            ControlCommand(
                "project.get_tempo_map",
                "Every tempo and time signature of the song, in order. A gradual tempo moves evenly over the beats to the next one (rit., accel.).",
                attributes: [.needsProject, .core]
            ) { context in tempoMapJSON(context.state) },
            ControlCommand(
                "project.set_tempo",
                "Sets the tempo (BPM in quarter notes, 20-400): the song's first one, or from 'at' on, adding a tempo change there or changing the one already there. MIDI, chords and the song range keep their bars; audio clips are stretched to it at the same pitch, except those taken out with clip.set_follow_tempo ('audio'). For a rit. or accel. set gradual on the tempo where it begins, and a second tempo where it ends.",
                properties: [
                    "bpm": ControlSchema.number("Beats per minute, 20-400 (decimals allowed)."),
                    "at": ControlSchema.position,
                    "gradual": ControlSchema.boolean("Move evenly from here to the next tempo change."),
                    "audio": audioSchema,
                ],
                required: ["bpm"],
                attributes: [.needsProject, .mutating, .core]
            ) { context in
                let state = context.state
                guard let bpm = try context.params.double("bpm"), (20...400).contains(bpm) else {
                    throw ControlError.invalid("bpm", "from 20 to 400")
                }
                try ClipCommands.notRecording(state)
                let audioMoves = try audioMoves(context.params, in: state)
                let gradual = try context.params.bool("gradual")
                let tick = try MIDICommands.tick(context.params, "at", in: state) ?? 0
                guard tick >= 0 else { throw ControlError.invalid("at", "within the song") }
                let rounded = (bpm * 100).rounded() / 100
                if tick == 0, gradual != true, state.tempoMap.hasOneTempo, !state.hasTimedContent {
                    state.audioEngine.commitBPM(rounded)
                } else {
                    try stopped(state)
                    state.setTempo(rounded, atTick: tick, isGradual: gradual, audioMoves: audioMoves)
                }
                return tempoMapJSON(state)
            },
            ControlCommand(
                "project.delete_tempo",
                "Removes the tempo change at 'at' (as project.get_tempo_map gives it); the tempo before it goes on. The song's first tempo stays.",
                properties: ["at": ControlSchema.position, "audio": audioSchema],
                required: ["at"],
                attributes: [.needsProject, .mutating, .stoppedOnly]
            ) { context in
                let state = context.state
                let tick = try MIDICommands.tick(context.params, "at", in: state) ?? 0
                // Positions given in seconds are rounded.
                guard let point = state.tempoMap.tempos.dropFirst().min(by: { abs($0.tick - tick) < abs($1.tick - tick) }),
                      abs(point.tick - tick) <= 4 else {
                    throw ControlError(.notFound, "No tempo change there.", field: "at", hint: "See project.get_tempo_map.")
                }
                state.deleteTempo(atTick: point.tick, audioMoves: try audioMoves(context.params, in: state))
                return tempoMapJSON(state)
            },
            ControlCommand(
                "project.set_meter",
                "Sets the time signature: 1-16 beats over 4 or 8, the song's first one, or from 'bar' on, adding a change there or changing the one already there. Notes and clips stay where they are; later changes stay at their bar numbers.",
                properties: [
                    "beats_per_bar": ControlSchema.integer("1-16."),
                    "beat_unit": ControlSchema.integer("4 or 8."),
                    "bar": ControlSchema.integer("Bar number from 1 (default 1)."),
                    "audio": audioSchema,
                ],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                let number = try context.params.int("bar") ?? 1
                guard (1...TempoMap.maximumBar).contains(number) else { throw ControlError.invalid("bar", "from 1") }
                let here = state.tempoMap.bar(number - 1).meter
                let beats = try context.params.int("beats_per_bar") ?? here.beatsPerBar
                let unit = try context.params.int("beat_unit") ?? here.beatUnit
                let meter = MusicalMeter(beatsPerBar: beats, beatUnit: unit)
                guard MusicalMeter.selectableBeatsPerBar.contains(beats) else { throw ControlError.invalid("beats_per_bar", "from 1 to 16") }
                guard MusicalMeter.selectableBeatUnits.contains(unit) else { throw ControlError.invalid("beat_unit", "4 or 8") }
                try ClipCommands.notRecording(state)
                if number == 1, state.tempoMap.meters.count == 1 {
                    state.audioEngine.commitMeter(meter)
                } else {
                    try stopped(state)
                    state.setMeter(meter, atBar: number - 1)
                }
                return tempoMapJSON(state)
            },
            ControlCommand(
                "project.delete_meter",
                "Removes the time signature change at 'bar'; the one before it goes on. The song's first one stays.",
                properties: ["bar": ControlSchema.integer("Bar number, as project.get_tempo_map gives it.")],
                required: ["bar"],
                attributes: [.needsProject, .mutating, .stoppedOnly]
            ) { context in
                let state = context.state
                let bar = (try context.params.int("bar") ?? 1) &- 1
                guard state.tempoMap.meters.dropFirst().contains(where: { $0.bar == bar }) else {
                    throw ControlError(.notFound, "No time signature change there.", field: "bar", hint: "See project.get_tempo_map.")
                }
                state.deleteMeter(atBar: bar)
                return tempoMapJSON(state)
            },
            ControlCommand(
                "project.set_song_range",
                "Places the song start / end flags (playback and export use them). null removes a flag; a missing key leaves it.",
                properties: ["start": ControlSchema.position, "end": ControlSchema.position],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                let keys = context.params.values.keys
                let start = try ControlUnits.position(context.params, "start", in: state)
                let end = try ControlUnits.position(context.params, "end", in: state)
                if let start, let end, end - start < 0.01 { throw ControlError.invalid("end", "after 'start'") }
                // Order so the start / end clamping does not bite: a new end
                // first when it moves later, else the start first.
                if keys.contains("end"), let end, end > (state.songEndTime ?? .infinity) {
                    state.setSongEnd(time: end)
                    if keys.contains("start") { state.setSongStart(time: start) }
                } else {
                    if keys.contains("start") { state.setSongStart(time: start) }
                    if keys.contains("end") { state.setSongEnd(time: end) }
                }
                return StateSerializer.state(state, full: false)["project"].flatMap { ($0 as? [String: Any])?["songRange"] } ?? [:]
            },
            ControlCommand(
                "project.set_punch_range",
                "Sets the punch-in / punch-out range and / or turns punch recording on or off.",
                properties: ["start": ControlSchema.position, "end": ControlSchema.position,
                             "enabled": ControlSchema.boolean("Punch on.")],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                try ClipCommands.notRecording(state)
                let beat = { (seconds: Double) in ControlUnits.ticks(seconds: seconds, in: state) / Double(MIDITiming.ticksPerBeat) }
                let start = try ControlUnits.position(context.params, "start", in: state).map(beat) ?? state.punchRange.startBeat
                let end = try ControlUnits.position(context.params, "end", in: state).map(beat) ?? state.punchRange.endBeat
                guard end > start else { throw ControlError.invalid("end", "after 'start'") }
                state.setPunchRange(startBeat: start, endBeat: end)
                // Also hands the range to the engine.
                state.setPunchEnabled(try context.params.bool("enabled") ?? state.punchRange.enabled)
                return StateSerializer.state(state, full: false)["project"].flatMap { ($0 as? [String: Any])?["punch"] } ?? [:]
            },
            ControlCommand(
                "transport.set_metronome",
                "Metronome on / off, volume (0-100 %) and timing offset (ms, -500…500).",
                properties: [
                    "enabled": ControlSchema.boolean("Click on."),
                    "volume": ControlSchema.number("0-100 %."),
                    "offset_ms": ControlSchema.number("Timing offset in ms."),
                ],
                attributes: [.needsProject]
            ) { context in
                let engine = context.state.audioEngine
                if let volume = try context.params.double("volume") {
                    guard (0...100).contains(volume) else { throw ControlError.invalid("volume", "from 0 to 100") }
                    engine.metronomeVolume = volume / 100
                }
                if let offset = try context.params.double("offset_ms") {
                    guard (-500...500).contains(offset) else { throw ControlError.invalid("offset_ms", "from -500 to 500") }
                    engine.metronomeTimingOffsetMs = offset
                }
                if let enabled = try context.params.bool("enabled") { engine.metronomeEnabled = enabled }
                return ["enabled": engine.metronomeEnabled, "volume": (engine.metronomeVolume * 100).rounded(),
                        "offsetMs": engine.metronomeTimingOffsetMs]
            },
            ControlCommand(
                "transport.set_record_options",
                "Recording and editing options: rollback (on, bars), MIDI record mode (overdub / replace), snap to grid, auto-scroll.",
                properties: [
                    "rollback": ControlSchema.boolean("Rollback recording on."),
                    "rollback_bars": ControlSchema.integer("Bars to roll back."),
                    "midi_record_mode": ControlSchema.string("overdub or replace.", enum: ["overdub", "replace"]),
                    "snap": ControlSchema.boolean("Snap to grid."),
                    "auto_scroll": ControlSchema.boolean("Follow the playhead."),
                ],
                attributes: [.needsProject]
            ) { context in
                let state = context.state
                let params = context.params
                try ClipCommands.notRecording(state)
                if let bars = try params.int("rollback_bars") {
                    let range = ProjectState.recordRollbackBarsRange
                    guard range.contains(bars) else { throw ControlError.invalid("rollback_bars", "from \(range.lowerBound) to \(range.upperBound)") }
                    state.recordRollbackBars = bars
                }
                if let mode = try params.string("midi_record_mode") {
                    guard let value = MIDIRecordMode(rawValue: mode) else { throw ControlError.invalid("midi_record_mode", "overdub or replace") }
                    state.midiRecordMode = value
                }
                if let rollback = try params.bool("rollback") { state.recordRollbackEnabled = rollback }
                if let snap = try params.bool("snap") { state.snapToGrid = snap }
                if let follow = try params.bool("auto_scroll") { state.autoScrollEnabled = follow }
                return ["rollback": state.recordRollbackEnabled, "rollbackBars": state.recordRollbackBars,
                        "midiRecordMode": state.midiRecordMode.rawValue, "snap": state.snapToGrid,
                        "autoScroll": state.autoScrollEnabled]
            },
        ]
    }
}
