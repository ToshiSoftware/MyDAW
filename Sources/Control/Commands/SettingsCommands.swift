import Foundation

/// Tempo, meter, song range, punch, metronome and recording options
/// (docs/AI_CONTROL_PLAN_en.md §5.1, §5.2). Not in Undo, as in the UI.
@MainActor
enum SettingsCommands {
    static var all: [ControlCommand] {
        [
            ControlCommand(
                "project.set_tempo",
                "Sets the tempo (BPM in quarter notes, 20-400). MIDI clips and notes keep their bars; audio clips keep their time in seconds (as when the tempo is changed in MyDAW).",
                properties: ["bpm": ControlSchema.number("Beats per minute, 20-400 (decimals allowed).")],
                required: ["bpm"],
                attributes: [.needsProject, .mutating, .core]
            ) { context in
                guard let bpm = try context.params.double("bpm"), (20...400).contains(bpm) else {
                    throw ControlError.invalid("bpm", "from 20 to 400")
                }
                try ClipCommands.notRecording(context.state)
                context.state.audioEngine.commitBPM((bpm * 100).rounded() / 100)
                return ["bpm": context.state.tempoMap.startBPM]
            },
            ControlCommand(
                "project.set_meter",
                "Sets the time signature for the whole project: 1-16 beats over 4 or 8. Nothing moves; bars and beats fall elsewhere.",
                properties: [
                    "beats_per_bar": ControlSchema.integer("1-16."),
                    "beat_unit": ControlSchema.integer("4 or 8."),
                ],
                attributes: [.needsProject, .mutating]
            ) { context in
                let engine = context.state.audioEngine
                let beats = try context.params.int("beats_per_bar") ?? engine.tempoMap.startMeter.beatsPerBar
                let unit = try context.params.int("beat_unit") ?? engine.tempoMap.startMeter.beatUnit
                let meter = MusicalMeter(beatsPerBar: beats, beatUnit: unit)
                guard MusicalMeter.selectableBeatsPerBar.contains(beats) else { throw ControlError.invalid("beats_per_bar", "from 1 to 16") }
                guard MusicalMeter.selectableBeatUnits.contains(unit) else { throw ControlError.invalid("beat_unit", "4 or 8") }
                try ClipCommands.notRecording(context.state)
                engine.commitMeter(meter)
                return ["meter": meter.text]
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
