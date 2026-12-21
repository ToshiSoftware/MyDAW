import Foundation

/// Volume automation, the [A] line of tracks and MASTER
/// (docs/AI_CONTROL_PLAN_en.md §5.10). Point edits are Undo steps, as in
/// the UI.
@MainActor
enum AutomationCommands {
    static let ownerProperties: [String: Any] = [
        "track": ControlSchema.track,
        "master": ControlSchema.boolean("MASTER's line instead of a track's."),
    ]
    static let pointsSchema: [String: Any] = [
        "type": "array", "items": ["type": "object"],
        "description": "[{at: position, db: level in dB (\"-inf\" … +12), curve: optional -1 … 1, the shape of the line from this point to the next: 0 straight (default), positive bulges upwards, negative downwards (e.g. 0.5 for a fade-in that rises quickly, -0.5 for a fade-out that drops quickly)}, …]",
    ]
    /// The UI keeps dots at least this far apart.
    static let spacing = 0.001

    static func owner(_ params: ControlParams, in state: ProjectState) throws -> (any VolumeAutomationOwner, String) {
        if try params.bool("master") == true { return (state.audioEngine.masterAutomation, "MASTER") }
        guard let value = params.raw("track") else { throw ControlError.invalid("track", "given (or 'master': true)") }
        let track = try ControlReferences.track(value, in: state)
        return (track, track.name)
    }

    static func level(_ value: Any, field: String) throws -> Double {
        if let text = value as? String, ["-inf", "-∞", "-infinity"].contains(text.lowercased()) { return 0 }
        let db: Double
        if let number = value as? NSNumber, !ControlParams.isBool(number) { db = number.doubleValue }
        else if let text = value as? String, let number = Double(text) { db = number }
        else { throw ControlError.invalid(field, "a level in dB or \"-inf\"") }
        guard db.isFinite, db <= VolumeAutomationScale.maximumDB + 0.001 else {
            throw ControlError.invalid(field, "at most +\(Int(VolumeAutomationScale.maximumDB)) dB")
        }
        return VolumeAutomationScale.level(forDB: db)
    }

    static func json(_ owner: any VolumeAutomationOwner, name: String, in state: ProjectState) -> [String: Any] {
        [
            "owner": name,
            "enabled": owner.isVolumeAutomationEnabled,
            "points": owner.volumeAutomation.map { point in
                var json: [String: Any] = [
                    "at": ControlUnits.positionJSON(seconds: point.time, in: state),
                    "db": VolumeAutomationScale.text(forLevel: point.level),
                ]
                if point.curve != 0 { json["curve"] = (point.curve * 1000).rounded() / 1000 }
                return json
            },
        ]
    }

    static func points(_ params: ControlParams, in state: ProjectState) throws -> [VolumeAutomationPoint] {
        guard let list = try params.array("points") else { throw ControlError.missing("points") }
        let points = try list.enumerated().map { index, item -> VolumeAutomationPoint in
            guard let object = item as? [String: Any], let at = object["at"], let db = object["db"] else {
                throw ControlError.invalid("points[\(index)]", "{at, db}")
            }
            var curve = 0.0
            if let value = object["curve"] {
                guard let number = value as? NSNumber, !ControlParams.isBool(number), number.doubleValue.isFinite,
                      abs(number.doubleValue) <= 1 else {
                    throw ControlError.invalid("points[\(index)].curve", "a number from -1 to 1")
                }
                curve = number.doubleValue
            }
            return VolumeAutomationPoint(time: try ControlUnits.seconds(from: at, in: state, field: "points[\(index)].at"),
                                         level: try level(db, field: "points[\(index)].db"), curve: curve)
        }
        let sorted = points.sorted { $0.time < $1.time }
        for (a, b) in zip(sorted, sorted.dropFirst()) where b.time - a.time < spacing {
            throw ControlError.invalid("points", "points at different positions (1 ms apart at least)")
        }
        return sorted
    }

    /// Replaces the dots in [start, end) (all when both are nil) as one Undo step.
    static func replace(_ owner: any VolumeAutomationOwner, with new: [VolumeAutomationPoint],
                        from start: Double?, to end: Double?, in state: ProjectState) {
        state.beginClipEdit()
        var kept = owner.volumeAutomation.filter { point in
            !((start.map { point.time >= $0 } ?? true) && (end.map { point.time < $0 } ?? true))
        }
        // A new dot takes the place of one too close to it.
        kept.removeAll { old in new.contains { abs($0.time - old.time) < spacing } }
        owner.volumeAutomation = (kept + new).sorted { $0.time < $1.time }
        state.endClipEdit()
        update(owner, in: state)
    }

    static func update(_ owner: any VolumeAutomationOwner, in state: ProjectState) {
        if let track = owner as? AudioTrack {
            state.controlUpdateVolumeAutomation(of: track)
        } else if let master = owner as? MasterVolumeAutomation {
            state.controlUpdateVolumeAutomation(of: master)
        }
    }

    static var all: [ControlCommand] {
        [
            ControlCommand(
                "automation.get",
                "A track's (or MASTER's) volume automation: whether [A] is on, and the points (position, dB). The line is apart from the fader: the gain is both.",
                properties: ownerProperties,
                attributes: [.needsProject]
            ) { context in
                let (owner, name) = try owner(context.params, in: context.state)
                return json(owner, name: name, in: context.state)
            },
            ControlCommand(
                "automation.set_enabled",
                "Turns a track's (or MASTER's) volume automation [A] on or off. Off, the line is kept but not played.",
                properties: ownerProperties.merging(["value": ControlSchema.boolean("On.")]) { first, _ in first },
                required: ["value"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                let (owner, name) = try owner(context.params, in: state)
                let value = try TrackCommands.requiredBool(context.params, "value")
                if owner.isVolumeAutomationEnabled != value {
                    owner.isVolumeAutomationEnabled = value
                    update(owner, in: state)
                }
                return json(owner, name: name, in: state)
            },
            ControlCommand(
                "automation.set_points",
                "Replaces the automation points between 'start' and 'end' (default: all) with the given ones; the line runs straight between points. Turn [A] on with automation.set_enabled for it to play. One Undo step.",
                properties: ownerProperties.merging([
                    "points": pointsSchema, "start": ControlSchema.position, "end": ControlSchema.position,
                ]) { first, _ in first },
                required: ["points"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                try ClipCommands.notRecording(state)
                let (owner, name) = try owner(context.params, in: state)
                let new = try points(context.params, in: state)
                let start = try ControlUnits.position(context.params, "start", in: state)
                let end = try ControlUnits.position(context.params, "end", in: state)
                replace(owner, with: new, from: start, to: end, in: state)
                return json(owner, name: name, in: state)
            },
            ControlCommand(
                "automation.add_points",
                "Adds points (a point at the same position replaces the old one). One Undo step.",
                properties: ownerProperties.merging(["points": pointsSchema]) { first, _ in first },
                required: ["points"],
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                try ClipCommands.notRecording(state)
                let (owner, name) = try owner(context.params, in: state)
                let new = try points(context.params, in: state)
                state.beginClipEdit()
                var list = owner.volumeAutomation.filter { old in !new.contains { abs($0.time - old.time) < spacing } }
                list.append(contentsOf: new)
                owner.volumeAutomation = list.sorted { $0.time < $1.time }
                state.endClipEdit()
                update(owner, in: state)
                return json(owner, name: name, in: state)
            },
            ControlCommand(
                "automation.delete_points",
                "Deletes the points between 'start' and 'end', or every point with 'all': true. One Undo step.",
                properties: ownerProperties.merging([
                    "start": ControlSchema.position, "end": ControlSchema.position,
                    "all": ControlSchema.boolean("Delete every point."),
                ]) { first, _ in first },
                attributes: [.needsProject, .mutating]
            ) { context in
                let state = context.state
                try ClipCommands.notRecording(state)
                let (owner, name) = try owner(context.params, in: state)
                let start = try ControlUnits.position(context.params, "start", in: state)
                let end = try ControlUnits.position(context.params, "end", in: state)
                let all = try context.params.bool("all") == true
                guard start != nil || end != nil || all else {
                    throw ControlError.invalid("start", "given (or 'end', or 'all': true)")
                }
                replace(owner, with: [], from: start, to: end, in: state)
                return json(owner, name: name, in: state)
            },
        ]
    }
}
