import AVFoundation
import Foundation

/// Plug-ins: inserts, instruments, parameters, presets and states
/// (docs/AI_CONTROL_PLAN_en.md §5.9). Not in Undo, as in the UI; a state
/// taken with plugin.get_state puts a plug-in back.
@MainActor
enum PluginCommands {
    static var all: [ControlCommand] {
        chainCommands + parameterCommands + stateCommands
    }

    // MARK: Addressing

    /// Where inserts live.
    @MainActor
    enum Chain {
        case track(AudioTrack)
        case fx(FXChannel)
        case master

        var pluginChain: PluginChain {
            switch self {
            case .track(let track): return .track(track.id)
            case .fx(let channel): return .fx(channel.id)
            case .master: return .master
            }
        }

        var name: String {
            switch self {
            case .track(let track): return track.name
            case .fx(let channel): return channel.name
            case .master: return "MASTER"
            }
        }

        @MainActor
        func plugins(in state: ProjectState) -> [TrackPluginDescriptor] {
            switch self {
            case .track(let track): return track.plugins
            case .fx(let channel): return channel.plugins
            case .master: return state.masterPlugins
            }
        }
    }

    static let chainProperties: [String: Any] = [
        "track": ControlSchema.track,
        "fx": ControlSchema.string("FX channel (ID, number or name)."),
        "master": ControlSchema.boolean("The MASTER chain."),
    ]

    static let pluginProperties: [String: Any] = chainProperties.merging([
        "plugin": ["description": "Plug-in ID (from plugin.list), its slot number from 1, or its name on the chain.",
                   "anyOf": [["type": "string"], ["type": "integer"]]],
        "instrument": ControlSchema.boolean("The instrument of 'track' instead of an insert."),
    ]) { first, _ in first }

    static func chain(_ params: ControlParams, in state: ProjectState) throws -> Chain {
        if try params.bool("master") == true { return .master }
        if let fx = params.raw("fx") { return .fx(try ControlReferences.fxChannel(fx, in: state)) }
        if let track = params.raw("track") { return .track(try ControlReferences.track(track, in: state)) }
        throw ControlError.invalid("track", "given (or 'fx', or 'master': true)")
    }

    @MainActor
    struct Target {
        let plugin: TrackPluginDescriptor
        let chain: Chain?
        /// The track whose instrument it is.
        let instrumentTrack: AudioTrack?

        var place: String {
            if let instrumentTrack { return "\(instrumentTrack.name) (instrument)" }
            return chain?.name ?? ""
        }
    }

    static func target(_ params: ControlParams, in state: ProjectState) throws -> Target {
        if try params.bool("instrument") == true {
            guard let value = params.raw("track") else { throw ControlError.missing("track") }
            let track = try ControlReferences.track(value, in: state)
            guard let instrument = track.instrument else {
                throw ControlError(.notFound, "Track \"\(track.name)\" has no instrument.", field: "track")
            }
            return Target(plugin: instrument, chain: nil, instrumentTrack: track)
        }
        guard let value = params.raw("plugin") else { throw ControlError.missing("plugin") }
        if let text = value as? String, let id = UUID(uuidString: text) {
            if let found = find(id, in: state) { return found }
            throw ControlError(.notFound, "No plug-in has ID \(text).", field: "plugin", hint: "List them with plugin.list.")
        }
        let chain = try chain(params, in: state)
        let plugins = chain.plugins(in: state)
        if let number = value as? NSNumber, !ControlParams.isBool(number) {
            guard number.doubleValue.rounded() == number.doubleValue, plugins.indices.contains(number.intValue &- 1) else {
                throw ControlError(.notFound, "\(chain.name) has no slot \(number) (it has \(plugins.count)).", field: "plugin")
            }
            return Target(plugin: plugins[number.intValue - 1], chain: chain, instrumentTrack: nil)
        }
        guard let text = value as? String else { throw ControlError.invalid("plugin", "an ID, a slot number or a name") }
        let matches = plugins.filter { $0.name == text }
        let partial = matches.isEmpty ? plugins.filter { $0.name.localizedCaseInsensitiveContains(text) } : matches
        guard partial.count == 1, let plugin = partial.first else {
            throw ControlError(partial.isEmpty ? .notFound : .invalidParams,
                               partial.isEmpty ? "No plug-in \"\(text)\" on \(chain.name)." : "Several plug-ins on \(chain.name) match \"\(text)\"; give the slot or ID.",
                               field: "plugin", data: ["slots": plugins.map(\.name)])
        }
        return Target(plugin: plugin, chain: chain, instrumentTrack: nil)
    }

    static func find(_ id: UUID, in state: ProjectState) -> Target? {
        for track in state.tracks {
            if let plugin = track.plugins.first(where: { $0.id == id }) { return Target(plugin: plugin, chain: .track(track), instrumentTrack: nil) }
            if let instrument = track.instrument, instrument.id == id { return Target(plugin: instrument, chain: nil, instrumentTrack: track) }
        }
        for channel in state.fxChannels {
            if let plugin = channel.plugins.first(where: { $0.id == id }) { return Target(plugin: plugin, chain: .fx(channel), instrumentTrack: nil) }
        }
        if let plugin = state.masterPlugins.first(where: { $0.id == id }) { return Target(plugin: plugin, chain: .master, instrumentTrack: nil) }
        return nil
    }

    static func slotJSON(_ plugin: TrackPluginDescriptor, slot: Int?, in state: ProjectState) -> [String: Any] {
        var entry: [String: Any] = [
            "id": plugin.id.uuidString,
            "name": plugin.name,
            "format": plugin.kind == .au ? "AU" : "VST3",
            "enabled": plugin.enabled,
            "loaded": state.audioEngine.controlAudioUnit(for: plugin.id) != nil || state.audioEngine.controlVST3Instance(for: plugin.id) != nil,
            "windowOpen": state.audioEngine.controlOpenPluginWindowIDs.contains(plugin.id),
        ]
        if let slot { entry["slot"] = slot }
        if state.audioEngine.unavailablePluginIDs.contains(plugin.id) { entry["unavailable"] = true }
        return entry
    }

    static func chainJSON(_ chain: Chain, in state: ProjectState) -> [String: Any] {
        ["chain": chain.name,
         "plugins": chain.plugins(in: state).enumerated().map { slotJSON($1, slot: $0 + 1, in: state) }]
    }

    // MARK: Inserts

    static var chainCommands: [ControlCommand] {
        [
            ControlCommand(
                "plugin.list_available",
                "The plug-ins MyDAW can use: effects (AU and VST3) or instruments (AU). Optional text filter.",
                properties: [
                    "type": ControlSchema.string("effect (default) or instrument.", enum: ["effect", "instrument"]),
                    "query": ControlSchema.string("Only names containing this."),
                ],
                attributes: [.core]
            ) { context in
                let manager = context.state.pluginManager
                let type = try context.params.string("type") ?? "effect"
                guard type == "effect" || type == "instrument" else { throw ControlError.invalid("type", "effect or instrument") }
                var list = type == "effect" ? manager.availablePlugins : manager.availableInstruments
                if let query = try context.params.string("query"), !query.isEmpty {
                    list = list.filter { $0.name.localizedCaseInsensitiveContains(query) }
                }
                return ["type": type, "plugins": list.map { ["name": $0.name, "format": $0.kind == .au ? "AU" : "VST3"] }]
            },
            ControlCommand(
                "plugin.list",
                "The inserts of a track, bus, FX channel or MASTER (slot, ID, name, format, on/off, loaded, window open), and a track's instrument.",
                properties: chainProperties,
                attributes: [.needsProject]
            ) { context in
                let state = context.state
                let chain = try chain(context.params, in: state)
                var result = chainJSON(chain, in: state)
                if case .track(let track) = chain, let instrument = track.instrument {
                    result["instrument"] = slotJSON(instrument, slot: nil, in: state)
                }
                return result
            },
            ControlCommand(
                "plugin.insert",
                "Inserts an effect (a name from plugin.list_available) on a track, bus, FX channel or MASTER, at the end or before a slot. Its window is not opened. Returns the chain with the new plug-in's ID.",
                properties: chainProperties.merging([
                    "name": ControlSchema.string("Plug-in name."),
                    "before": ControlSchema.integer("Slot number (from 1) to insert before."),
                ]) { first, _ in first },
                required: ["name"],
                attributes: [.needsProject, .mutating, .stoppedOnly, .core]
            ) { context in
                let state = context.state
                let chain = try chain(context.params, in: state)
                let descriptor = try ControlReferences.plugin(try context.params.requiredString("name"),
                                                              in: state.pluginManager.availablePlugins,
                                                              kindName: "effect", field: "name")
                let before = try context.params.int("before")
                let existing = chain.plugins(in: state)
                if let before, !existing.indices.contains(before - 1) {
                    throw ControlError.invalid("before", "a slot from 1 to \(existing.count)")
                }
                let ids = Set(existing.map(\.id))
                switch chain {
                case .track(let track): state.insertPlugin(descriptor, into: track.id)
                case .fx(let channel): state.insertPlugin(descriptor, intoFX: channel.id)
                case .master: state.insertMasterPlugin(descriptor)
                }
                guard let added = chain.plugins(in: state).first(where: { !ids.contains($0.id) }) else {
                    throw ControlError(.internalError, "The plug-in was not inserted.")
                }
                if let before {
                    state.dropPlugin(added.id, before: existing[before - 1].id, on: chain.pluginChain)
                }
                var result = chainJSON(chain, in: state)
                result["inserted"] = added.id.uuidString
                return result
            },
            ControlCommand(
                "plugin.remove",
                "Removes an insert with its settings.",
                properties: pluginProperties,
                required: ["plugin"],
                attributes: [.needsProject, .mutating, .destructive, .stoppedOnly],
                confirmation: { context in
                    let name = (try? target(context.params, in: context.state))?.plugin.name ?? "the plug-in"
                    return "Removing \(name) loses its settings (not undoable). plugin.get_state first keeps them."
                }
            ) { context in
                let state = context.state
                let target = try target(context.params, in: state)
                guard let chain = target.chain else { throw ControlError.invalid("plugin", "an insert (use track.set_instrument for instruments)") }
                switch chain {
                case .track(let track): state.removePlugin(target.plugin.id, from: track.id)
                case .fx(let channel): state.removePlugin(target.plugin.id, fromFX: channel.id)
                case .master: state.removeMasterPlugin(target.plugin.id)
                }
                return chainJSON(chain, in: state)
            },
            ControlCommand(
                "plugin.move",
                "Moves an insert before another slot of the same chain, or to the end (before omitted).",
                properties: pluginProperties.merging(["before": ControlSchema.integer("Slot number (from 1).")]) { first, _ in first },
                required: ["plugin"],
                attributes: [.needsProject, .mutating, .stoppedOnly]
            ) { context in
                let state = context.state
                let target = try target(context.params, in: state)
                guard let chain = target.chain else { throw ControlError.invalid("plugin", "an insert") }
                let plugins = chain.plugins(in: state)
                var beforeID: UUID?
                if let before = try context.params.int("before") {
                    guard plugins.indices.contains(before - 1) else { throw ControlError.invalid("before", "a slot from 1 to \(plugins.count)") }
                    beforeID = plugins[before - 1].id
                }
                state.dropPlugin(target.plugin.id, before: beforeID, on: chain.pluginChain)
                return chainJSON(chain, in: state)
            },
            ControlCommand(
                "plugin.set_enabled",
                "Turns an insert on or off (bypass).",
                properties: pluginProperties.merging(["value": ControlSchema.boolean("On.")]) { first, _ in first },
                required: ["plugin", "value"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                let target = try target(context.params, in: state)
                let value = try TrackCommands.requiredBool(context.params, "value")
                guard let chain = target.chain else { throw ControlError.invalid("plugin", "an insert") }
                if target.plugin.enabled != value {
                    switch chain {
                    case .track(let track): state.togglePlugin(target.plugin.id, on: track.id)
                    case .fx(let channel): state.togglePlugin(target.plugin.id, onFX: channel.id)
                    case .master: state.toggleMasterPlugin(target.plugin.id)
                    }
                }
                return chainJSON(chain, in: state)
            },
            ControlCommand(
                "plugin.open_ui",
                "Opens a plug-in's (or instrument's) window, as the user does.",
                properties: pluginProperties,
                attributes: [.needsProject]
            ) { context in
                let target = try target(context.params, in: context.state)
                context.state.audioEngine.openPluginUI(pluginID: target.plugin.id)
                return ["opened": target.plugin.name]
            },
            ControlCommand(
                "plugin.close_ui",
                "Closes a plug-in's (or instrument's) window.",
                properties: pluginProperties,
                attributes: [.needsProject]
            ) { context in
                let target = try target(context.params, in: context.state)
                context.state.audioEngine.controlClosePluginUI(pluginID: target.plugin.id)
                return ["closed": target.plugin.name]
            },
        ]
    }

    // MARK: Parameters

    enum Live {
        case au(AUAudioUnit)
        case vst3(VST3NativeInstance)
    }

    static func live(_ target: Target, in state: ProjectState) throws -> Live {
        if let unit = state.audioEngine.controlAudioUnit(for: target.plugin.id) { return .au(unit) }
        if let instance = state.audioEngine.controlVST3Instance(for: target.plugin.id) { return .vst3(instance) }
        if state.audioEngine.unavailablePluginIDs.contains(target.plugin.id) {
            throw ControlError(.notFound, "\(target.plugin.name) could not be loaded.")
        }
        throw ControlError(.busy, "\(target.plugin.name) is still loading.", hint: "Try again in a moment.")
    }

    static func auParameterJSON(_ parameter: AUParameter) -> [String: Any] {
        var entry: [String: Any] = [
            "param": parameter.address,
            "id": parameter.identifier,
            "name": parameter.displayName,
            "value": Double(parameter.value),
            "min": Double(parameter.minValue),
            "max": Double(parameter.maxValue),
            "text": parameter.string(fromValue: nil),
        ]
        if let unit = parameter.unitName, !unit.isEmpty { entry["unit"] = unit }
        if let strings = parameter.valueStrings, !strings.isEmpty { entry["choices"] = strings }
        if !parameter.flags.contains(.flag_IsWritable) { entry["readOnly"] = true }
        return entry
    }

    static func vst3ParameterJSON(_ info: VST3NativeInstance.ParameterInfo, instance: VST3NativeInstance) -> [String: Any] {
        let value = instance.normalizedValue(of: info.id)
        var entry: [String: Any] = [
            "param": info.id,
            "name": info.title,
            "value": value,
            "min": 0.0,
            "max": 1.0,
            "normalized": true,
        ]
        if let text = instance.displayText(of: info.id, normalized: value) { entry["text"] = text }
        if !info.units.isEmpty { entry["unit"] = info.units }
        if info.stepCount > 0 { entry["steps"] = info.stepCount + 1 }
        if info.isReadOnly { entry["readOnly"] = true }
        return entry
    }

    static func auParameters(_ unit: AUAudioUnit) -> [AUParameter] {
        unit.parameterTree?.allParameters ?? []
    }

    /// The parameter named by `param`: address / ID number, identifier, or name.
    static func auParameter(_ value: Any, in unit: AUAudioUnit) throws -> AUParameter {
        let parameters = auParameters(unit)
        if let number = value as? NSNumber, !ControlParams.isBool(number),
           let found = parameters.first(where: { $0.address == number.uint64Value }) {
            return found
        }
        if let text = value as? String {
            if let found = parameters.first(where: { $0.identifier == text })
                ?? parameters.first(where: { $0.displayName == text })
                ?? parameters.first(where: { $0.displayName.caseInsensitiveCompare(text) == .orderedSame }) {
                return found
            }
            if let address = UInt64(text), let found = parameters.first(where: { $0.address == address }) { return found }
        }
        throw ControlError(.notFound, "No parameter \(value).", field: "param", hint: "List them with plugin.list_params.")
    }

    static func vst3Parameter(_ value: Any, in instance: VST3NativeInstance) throws -> VST3NativeInstance.ParameterInfo {
        let parameters = instance.parameters()
        if let number = value as? NSNumber, !ControlParams.isBool(number),
           let found = parameters.first(where: { $0.id == number.uint32Value }) {
            return found
        }
        if let text = value as? String {
            if let found = parameters.first(where: { $0.title == text })
                ?? parameters.first(where: { $0.title.caseInsensitiveCompare(text) == .orderedSame }) {
                return found
            }
            if let id = UInt32(text), let found = parameters.first(where: { $0.id == id }) { return found }
        }
        throw ControlError(.notFound, "No parameter \(value).", field: "param", hint: "List them with plugin.list_params.")
    }

    static var parameterCommands: [ControlCommand] {
        [
            ControlCommand(
                "plugin.list_params",
                "A plug-in's parameters: param (address / ID), name, value, range, unit, shown text, choices. AU values are in the parameter's own units (min…max); VST3 values are normalized 0…1. Optional name filter.",
                properties: pluginProperties.merging(["query": ControlSchema.string("Only names containing this.")]) { first, _ in first },
                attributes: [.needsProject]
            ) { context in
                let state = context.state
                let target = try target(context.params, in: state)
                let query = try context.params.string("query") ?? ""
                let parameters: [[String: Any]]
                switch try live(target, in: state) {
                case .au(let unit):
                    parameters = auParameters(unit)
                        .filter { query.isEmpty || $0.displayName.localizedCaseInsensitiveContains(query) }
                        .map(auParameterJSON)
                case .vst3(let instance):
                    parameters = instance.parameters()
                        .filter { !$0.isHidden && (query.isEmpty || $0.title.localizedCaseInsensitiveContains(query)) }
                        .map { vst3ParameterJSON($0, instance: instance) }
                }
                return ["plugin": target.plugin.name, "place": target.place, "params": parameters]
            },
            ControlCommand(
                "plugin.get_param",
                "One parameter's value and shown text.",
                properties: pluginProperties.merging(["param": ["description": "Address / ID (number), identifier or name.",
                                                                "anyOf": [["type": "integer"], ["type": "string"]]]]) { first, _ in first },
                required: ["param"],
                attributes: [.needsProject]
            ) { context in
                let state = context.state
                let target = try target(context.params, in: state)
                let value = context.params.raw("param")!
                switch try live(target, in: state) {
                case .au(let unit): return auParameterJSON(try auParameter(value, in: unit))
                case .vst3(let instance): return vst3ParameterJSON(try vst3Parameter(value, in: instance), instance: instance)
                }
            },
            ControlCommand(
                "plugin.set_param",
                "Sets parameters, as the user turning them in the plug-in's window (not undoable). 'value' is in the parameter's units (AU) or normalized 0…1 (VST3); for a parameter with choices, the choice's text also works. Several at once: 'params': [{param, value}, …].",
                properties: pluginProperties.merging([
                    "param": ["description": "Address / ID (number), identifier or name.", "anyOf": [["type": "integer"], ["type": "string"]]],
                    "value": ["description": "New value (or a choice's text).", "anyOf": [["type": "number"], ["type": "string"], ["type": "boolean"]]],
                    "params": ["type": "array", "items": ["type": "object"], "description": "[{param, value}, …]"],
                ]) { first, _ in first },
                attributes: [.needsProject, .mutating, .core]
            ) { context in
                let state = context.state
                let params = context.params
                let target = try target(params, in: state)
                var changes: [(Any, Any)] = []
                if let list = try params.array("params") {
                    for (index, item) in list.enumerated() {
                        guard let object = item as? [String: Any], let param = object["param"], let value = object["value"] else {
                            throw ControlError.invalid("params[\(index)]", "{param, value}")
                        }
                        changes.append((param, value))
                    }
                } else {
                    guard let param = params.raw("param") else { throw ControlError.missing("param") }
                    guard let value = params.raw("value") else { throw ControlError.missing("value") }
                    changes.append((param, value))
                }
                var results: [[String: Any]] = []
                switch try live(target, in: state) {
                case .au(let unit):
                    // Check everything before changing anything.
                    let resolved: [(AUParameter, AUValue)] = try changes.map { param, value in
                        let parameter = try auParameter(param, in: unit)
                        guard parameter.flags.contains(.flag_IsWritable) else {
                            throw ControlError.invalid("param", "a writable parameter (\(parameter.displayName) is read-only)")
                        }
                        let number: Double
                        if let n = value as? NSNumber {
                            number = n.doubleValue
                        } else if let text = value as? String, let index = parameter.valueStrings?.firstIndex(where: { $0.caseInsensitiveCompare(text) == .orderedSame }) {
                            number = Double(parameter.minValue) + Double(index)
                        } else if let text = value as? String, let n = Double(text) {
                            number = n
                        } else {
                            throw ControlError.invalid("value", "a number\(parameter.valueStrings.map { " or one of \($0.joined(separator: ", "))" } ?? "")")
                        }
                        guard number >= Double(parameter.minValue) - 1e-6, number <= Double(parameter.maxValue) + 1e-6 else {
                            throw ControlError.invalid("value", "from \(parameter.minValue) to \(parameter.maxValue) for \(parameter.displayName)")
                        }
                        return (parameter, AUValue(number))
                    }
                    for (parameter, value) in resolved {
                        parameter.setValue(value, originator: nil)
                        results.append(auParameterJSON(parameter))
                    }
                case .vst3(let instance):
                    let resolved: [(VST3NativeInstance.ParameterInfo, Double)] = try changes.map { param, value in
                        let info = try vst3Parameter(param, in: instance)
                        guard !info.isReadOnly else { throw ControlError.invalid("param", "a writable parameter (\(info.title) is read-only)") }
                        var number: Double?
                        if let n = value as? NSNumber { number = n.doubleValue }
                        else if let text = value as? String { number = Double(text) }
                        if number == nil, let text = value as? String, info.stepCount > 0 {
                            // A choice by its shown text.
                            for step in 0...info.stepCount {
                                let normalized = Double(step) / Double(info.stepCount)
                                if instance.displayText(of: info.id, normalized: normalized)?.caseInsensitiveCompare(text) == .orderedSame {
                                    number = normalized
                                    break
                                }
                            }
                        }
                        guard let number, (0...1).contains(number) else {
                            throw ControlError.invalid("value", "a normalized value 0…1 for \(info.title)")
                        }
                        return (info, number)
                    }
                    for (info, value) in resolved {
                        instance.setNormalizedValue(value, of: info.id)
                        results.append(vst3ParameterJSON(info, instance: instance))
                    }
                }
                return ["plugin": target.plugin.name, "params": results]
            },
        ]
    }

    // MARK: Presets and states

    /// A plug-in's preset guide for AI control: ~/Documents/MyDAW/AIGuides/
    /// <name>.md, the name without the "Vendor: " part (installed with the
    /// plug-in; MyDAW ships none).
    static func presetGuide(for pluginName: String) -> String? {
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents/MyDAW/AIGuides", isDirectory: true)
        let shortName = pluginName.components(separatedBy: ": ").last ?? pluginName
        for name in [shortName, pluginName] where !name.contains("/") {
            if let text = try? String(contentsOf: folder.appendingPathComponent(name + ".md"), encoding: .utf8) {
                return text
            }
        }
        return nil
    }

    static var stateCommands: [ControlCommand] {
        [
            ControlCommand(
                "plugin.list_presets",
                "An AU plug-in's factory and user presets (number, name), plus \"guide\" (what each preset sounds like; for drums the note map and playable range) when ~/Documents/MyDAW/AIGuides/<plug-in name>.md exists: choose from it instead of trying presets. VST3 presets are not offered.",
                properties: pluginProperties,
                attributes: [.needsProject]
            ) { context in
                let state = context.state
                let target = try target(context.params, in: state)
                guard case .au(let unit) = try live(target, in: state) else {
                    throw ControlError.invalid("plugin", "an AU plug-in (VST3 presets are not supported)")
                }
                var result: [String: Any] = [
                    "plugin": target.plugin.name,
                    "factory": (unit.factoryPresets ?? []).map { ["number": $0.number, "name": $0.name] },
                    "user": unit.userPresets.map { ["number": $0.number, "name": $0.name] },
                ]
                if let current = unit.currentPreset { result["current"] = ["number": current.number, "name": current.name] }
                if let guide = presetGuide(for: target.plugin.name) { result["guide"] = guide }
                return result
            },
            ControlCommand(
                "plugin.load_preset",
                "Loads an AU preset by number or name (factory first, then user).",
                properties: pluginProperties.merging(["preset": ["description": "Preset number or name.",
                                                                 "anyOf": [["type": "integer"], ["type": "string"]]]]) { first, _ in first },
                required: ["preset"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                let target = try target(context.params, in: state)
                guard case .au(let unit) = try live(target, in: state) else {
                    throw ControlError.invalid("plugin", "an AU plug-in")
                }
                let value = context.params.raw("preset")!
                let all = (unit.factoryPresets ?? []) + unit.userPresets
                let preset: AUAudioUnitPreset?
                if let number = value as? NSNumber, !ControlParams.isBool(number) {
                    preset = all.first { $0.number == number.intValue }
                } else if let text = value as? String {
                    preset = all.first { $0.name == text } ?? all.first { $0.name.caseInsensitiveCompare(text) == .orderedSame }
                        ?? Int(text).flatMap { n in all.first { $0.number == n } }
                } else {
                    preset = nil
                }
                guard let preset else {
                    throw ControlError(.notFound, "No preset \(value).", field: "preset", hint: "List them with plugin.list_presets.")
                }
                // The plug-in may raise on a preset it cannot read.
                let failure = ObjCExceptionCatcher.run {
                    if preset.number < 0, let presetState = try? unit.presetState(for: preset) {
                        unit.fullStateForDocument = presetState
                    }
                    unit.currentPreset = preset
                }
                if let failure {
                    throw ControlError(.internalError, "The plug-in could not load the preset: \(failure)", field: "preset")
                }
                return ["plugin": target.plugin.name, "preset": ["number": preset.number, "name": preset.name]]
            },
            ControlCommand(
                "plugin.get_state",
                "A plug-in's whole state (base64), to put back later with plugin.set_state (e.g. before trying parameter changes).",
                properties: pluginProperties,
                attributes: [.needsProject]
            ) { context in
                let state = context.state
                let target = try target(context.params, in: state)
                guard let data = state.audioEngine.controlStateData(for: target.plugin.id) else {
                    throw ControlError(.busy, "\(target.plugin.name) has no state yet.", hint: "Try again in a moment.")
                }
                return ["plugin": target.plugin.name, "id": target.plugin.id.uuidString,
                        "format": target.plugin.kind == .au ? "AU" : "VST3", "state": data.base64EncodedString()]
            },
            ControlCommand(
                "plugin.set_state",
                "Puts back a state taken with plugin.get_state (same plug-in type).",
                properties: pluginProperties.merging(["state": ControlSchema.string("Base64 from plugin.get_state.")]) { first, _ in first },
                required: ["state"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                let target = try target(context.params, in: state)
                guard let data = Data(base64Encoded: try context.params.requiredString("state")) else {
                    throw ControlError.invalid("state", "base64 text from plugin.get_state")
                }
                _ = try live(target, in: state)
                guard state.audioEngine.controlRestoreState(data, for: target.plugin.id) else {
                    throw ControlError(.invalidParams, "\(target.plugin.name) did not accept the state.", field: "state")
                }
                return ["plugin": target.plugin.name, "restored": true]
            },
        ]
    }
}
