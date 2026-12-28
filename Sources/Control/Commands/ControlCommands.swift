import Foundation

/// Every command, by domain. Each domain file adds its list here.
@MainActor
enum ControlCommands {
    static func registerAll(in registry: CommandRegistry) {
        registry.register(SystemCommands.all(registry: registry))
        registry.register(ProjectCommands.all)
        registry.register(TransportCommands.all)
        registry.register(TrackCommands.all)
        registry.register(ClipCommands.all)
        registry.register(TakeCommands.all)
        registry.register(MIDICommands.all)
        registry.register(ChordCommands.all)
        registry.register(SettingsCommands.all)
        registry.register(PluginCommands.all)
        registry.register(AutomationCommands.all)
        registry.register(ExportCommands.all)
        registry.register(AnalyzeViewCommands.all)
        registry.register(BatchCommands.all(registry: registry))
    }

    /// Waits on the main actor until `condition` holds or `timeout` passes;
    /// returns whether it held.
    static func wait(timeout: TimeInterval, until condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return true
    }
}

// MARK: - system.*

@MainActor
enum SystemCommands {
    static func all(registry: CommandRegistry) -> [ControlCommand] {
        [
            ControlCommand(
                "system.ping",
                "Checks that MyDAW answers. Returns its version, the protocol version and whether a project is open."
            ) { context in
                [
                    "app": "MyDAW",
                    "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
                    "protocol": ControlProtocol.version,
                    "projectOpen": context.state.isProjectOpen,
                    "project": context.state.openProjectName as Any,
                ]
            },
            ControlCommand(
                "system.list_commands",
                "Lists every command with its parameters (JSON Schema) and attributes. 'domain' filters by the part before the dot.",
                properties: ["domain": ControlSchema.string("Only commands of this domain, e.g. \"transport\".")]
            ) { context in
                let domain = try context.params.string("domain")
                let names = registry.order.filter { name in
                    guard let domain else { return true }
                    return name.hasPrefix(domain + ".") || name == domain
                }
                return ["commands": names.compactMap { registry.commands[$0]?.listing }]
            },
            ControlCommand(
                "system.describe",
                "How to use the commands: references, units, confirmation. Read this first."
            ) { _ in
                ["text": describeText, "protocol": ControlProtocol.version]
            },
        ]
    }

    static let describeText = """
    MyDAW external control.

    References
    - Tracks: "track" takes the track ID, its number from the top of the arranger (1-based, folder rows not counted) or its exact name. Buses are found by ID or name. If several tracks share a name, give the ID or number.
    - FX channels: "fx" takes the ID, the number (1-based) or the name.

    Positions
    - "bar:beat:tick": bar and beat from 1 in the project's meter; ticks within the beat (960 per quarter note, 480 per eighth-note beat in x/8). "9:1:0" is the downbeat of bar 9.
    - A number: quarter-note beats from the start (0 = the very start).
    - {"sec": 12.5}: seconds from the start. Also {"beat": n}, {"tick": n}, {"bbt": "…"}.
    Returned positions carry all three: {"bbt": "9:1:0", "beat": 32, "sec": 16}.

    Levels: dB ("-inf" for silence). Pan: -100 (left) … +100 (right).

    Clips and notes
    - Clips: "clip" takes the clip ID (from clip.list / midiclip.list), or its number together with "track".
    - Note starts are timeline positions (as above), not offsets in the clip.
    - Lengths: quarter-note beats (0.5 = an eighth), a note value "1/8", "1/16t", "1/4.", or {"tick": n}.
    - Pitches: 0-127 or a name; MyDAW names C3 = 60 (as its piano roll), so C4 = 72.
    - Drums: midi.drum_map gives the kit's note numbers.
    - Chord names: the chord track under the ruler (one per project). chord.add writes names over spans (one bar by default), chord.list reads them.
    - Several edits as one Undo step: batch.
    - Track and mixer changes are not in Undo (as in MyDAW's UI); clip, MIDI, chord and automation edits are.

    Takes
    - An audio track in take mode has takes: "track" plus "take" (the number shown, e.g. 1 for TAKE 01). Takes are not counted in track numbers; a track's "takes" in project.get_state and take.list show them.
    - The track itself plays its own clips. One take per track can be soloed (take.set_solo): it then plays instead of the track, also in exports.
    - To build the best version ("comping"), copy ranges of takes to the track with take.copy_to_track. clip.* commands edit clips in takes by clip ID, or by number with "track" and "take".

    Group folders
    - A folder with "group": true (folder.set) holds tracks recorded together, such as the microphones of a drum kit. clip.*, range.*, take.*, track.set_record_arm and track.set_input_monitor on one of its audio tracks work on all of them; the result lists the others under "group".
    - Send such a command for ONE track only: repeating it for the others would apply it again (reversed twice, copied several times, gain changed again).
    - Volume, pan, M, S, plug-ins, sends and automation stay per track, for the balance of the microphones.
    - A track with takes cannot become part of a group. track.duplicate and folder.duplicate with "without_takes": true make copies that can.

    Plug-ins
    - Inserts are addressed by "track" / "fx" / "master": true plus "plugin" (ID, slot from 1, or name); a track's instrument by "track" + "instrument": true.
    - Parameter values: AU in the parameter's own units (min…max from plugin.list_params), VST3 normalized 0…1; a choice's text also works.
    - Parameter changes are not undoable: take plugin.get_state first to be able to go back (plugin.set_state).
    - Sounds: plugin.list_presets, then plugin.load_preset (number or name). When its result has a "guide", pick the preset from it; don't search files or other projects for presets.
    - Before writing notes for an instrument you have not used yet (drums especially), call plugin.list_presets with "instrument": true: a "guide" may give its note map and playable range.

    Export and analysis
    - export.mix renders offline in the background, usually faster than the song plays; poll export.status until done, then analyze.file measures the file (LUFS, peak).
    - The AI cannot hear: use analyze.* and view.screenshot to check results.

    Rules
    - Commands run one at a time in the order sent.
    - Destructive commands answer NEEDS_CONFIRMATION with what would be lost. Ask the user, then send the same command with "confirm": true. MyDAW itself never shows a dialog for an external command.
    - Commands marked stoppedOnly answer ENGINE_RUNNING during playback: stop first.
    - BUSY means the user is dragging in MyDAW or something long is running: wait a moment and retry.
    - External commands never change what the user has selected on screen.
    - Clip and MIDI edits go into MyDAW's Undo history like the user's own (edit.undo).
    - project.save saves; MyDAW asks the user about unsaved changes only when quitting.
    """
}

/// `batch` (docs/AI_CONTROL_PLAN_en.md §4.5): several commands in order, their
/// clip / MIDI / automation edits one Undo step.
@MainActor
enum BatchCommands {
    static func all(registry: CommandRegistry) -> [ControlCommand] {
        [
            ControlCommand(
                "batch",
                "Runs commands in order: {commands: [{command, params}], atomic}. Their clip, MIDI and automation edits become one Undo step. With atomic (default true), a failure undoes the clip / MIDI edits made so far and stops (track and mixer changes are not undone). Returns each command's result.",
                properties: [
                    "commands": ["type": "array", "items": ["type": "object"],
                                 "description": "[{\"command\": \"midi.add_notes\", \"params\": {…}}, …]"],
                    "atomic": ControlSchema.boolean("Undo the batch's clip / MIDI edits when one command fails (default true)."),
                ],
                required: ["commands"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                guard let list = try context.params.array("commands"), !list.isEmpty else {
                    throw ControlError.invalid("commands", "a non-empty list")
                }
                let steps: [(String, [String: Any])] = try list.enumerated().map { index, item in
                    guard let object = item as? [String: Any], let command = object["command"] as? String else {
                        throw ControlError.invalid("commands[\(index)]", "{\"command\": name, \"params\": {…}}")
                    }
                    guard command != "batch" else { throw ControlError.invalid("commands[\(index)]", "a command other than batch") }
                    let params = object["params"] as? [String: Any] ?? [:]
                    return (command, params)
                }
                let atomic = try context.params.bool("atomic") ?? true
                let undoStepsBefore = state.undoStepCount
                var results: [Any] = []
                var failure: (index: Int, error: Error)?
                state.beginClipEdit()
                state.clipEditHoldDepth += 1
                for (index, step) in steps.enumerated() {
                    do {
                        results.append(try await registry.run(step.0, params: step.1, state: state))
                    } catch {
                        failure = (index, error)
                        break
                    }
                }
                state.clipEditHoldDepth -= 1
                state.endClipEdit()
                state.audioEngine.syncAfterClipEdit(state.tracks, fxChannels: state.fxChannels)
                guard let failure else { return ["results": results] }
                var rolledBack = false
                if atomic, state.undoStepCount > undoStepsBefore, !state.audioEngine.isPlaying {
                    state.undo()
                    rolledBack = true
                }
                let inner = failure.error as? ControlError
                    ?? ControlError(.internalError, failure.error.localizedDescription)
                var data = inner.data
                data["failedIndex"] = failure.index
                data["failedCommand"] = steps[failure.index].0
                data["completed"] = results
                data["rolledBack"] = rolledBack
                throw ControlError(inner.reason, "Command \(failure.index + 1) (\(steps[failure.index].0)) failed: \(inner.message)",
                                   field: inner.field, hint: inner.hint, data: data)
            },
        ]
    }
}
