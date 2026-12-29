import Foundation
import SwiftUI

/// Units and references of the command layer (docs/AI_CONTROL_PLAN_en.md §4.2,
/// §4.3).
///
/// Positions: a `"bar:beat:tick"` string (1-based bar and beat of the
/// project's meter, ticks at 960 per quarter note scaled to the meter's beat),
/// a number of quarter-note beats from the start (the unit the project file
/// uses), or an object `{"sec": s}` / `{"beat": b}` / `{"bbt": "…"}` /
/// `{"tick": t}`.
@MainActor
enum ControlUnits {
    static func meter(_ state: ProjectState) -> MusicalMeter { state.audioEngine.meter }
    static func bpm(_ state: ProjectState) -> Double { max(20.0, min(400.0, state.audioEngine.bpm)) }

    static func seconds(ticks: Double, in state: ProjectState) -> Double {
        ticks / Double(MIDITiming.ticksPerBeat) * 60.0 / bpm(state)
    }

    static func ticks(seconds: Double, in state: ProjectState) -> Double {
        seconds * bpm(state) / 60.0 * Double(MIDITiming.ticksPerBeat)
    }

    /// Past what `seconds(from:)` accepts in any meter and tempo.
    private static let maximumBar = 1_000_000_000

    /// Ticks from the start for a `bar:beat:tick` string.
    static func ticks(bbt text: String, in state: ProjectState, field: String) throws -> Double {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard (1...3).contains(parts.count),
              let bar = Int(parts[0]), bar >= 1, bar <= maximumBar else {
            throw ControlError.invalid(field, "a position like \"5:1:0\" (bar:beat:tick, bar and beat from 1)")
        }
        let meter = meter(state)
        let beat = parts.count > 1 ? Int(parts[1]) : 1
        let tick = parts.count > 2 ? Double(parts[2]) : 0
        guard let beat, beat >= 1, beat <= meter.beatsPerBar,
              let tick, tick >= 0, tick < Double(meter.ticksPerBeat) else {
            throw ControlError.invalid(
                field,
                "a position like \"5:1:0\": beat 1–\(meter.beatsPerBar) in \(meter.text), tick 0–\(meter.ticksPerBeat - 1)"
            )
        }
        return Double((bar - 1) * meter.ticksPerBar + (beat - 1) * meter.ticksPerBeat) + tick
    }

    /// A position in seconds from any of the accepted forms.
    static func seconds(from value: Any, in state: ProjectState, field: String) throws -> Double {
        let seconds: Double
        switch value {
        case let text as String:
            if let beats = Double(text) {
                seconds = Self.seconds(ticks: beats * Double(MIDITiming.ticksPerBeat), in: state)
            } else {
                seconds = Self.seconds(ticks: try ticks(bbt: text, in: state, field: field), in: state)
            }
        case let number as NSNumber where !ControlParams.isBool(number):
            seconds = Self.seconds(ticks: number.doubleValue * Double(MIDITiming.ticksPerBeat), in: state)
        case let object as [String: Any]:
            if let sec = (object["sec"] as? NSNumber)?.doubleValue {
                seconds = sec
            } else if let beat = (object["beat"] as? NSNumber)?.doubleValue {
                seconds = Self.seconds(ticks: beat * Double(MIDITiming.ticksPerBeat), in: state)
            } else if let tick = (object["tick"] as? NSNumber)?.doubleValue {
                seconds = Self.seconds(ticks: tick, in: state)
            } else if let bbt = object["bbt"] as? String {
                seconds = Self.seconds(ticks: try ticks(bbt: bbt, in: state, field: field), in: state)
            } else {
                throw ControlError.invalid(field, "a position: {\"sec\":…}, {\"beat\":…}, {\"tick\":…} or {\"bbt\":\"bar:beat:tick\"}")
            }
        default:
            throw ControlError.invalid(field, "a position (\"bar:beat:tick\", quarter-note beats, or {\"sec\":…})")
        }
        guard seconds.isFinite, seconds >= 0 else {
            throw ControlError.invalid(field, "a position at or after the start")
        }
        guard seconds <= ProjectFileLimits.maximumSeconds else {
            throw ControlError.invalid(field, "a position within the project's length limit")
        }
        return seconds
    }

    static func position(_ params: ControlParams, _ key: String, in state: ProjectState) throws -> Double? {
        guard let value = params.raw(key) else { return nil }
        return try seconds(from: value, in: state, field: key)
    }

    static func bbtText(ticks: Double, in state: ProjectState) -> String {
        let meter = meter(state)
        let position = meter.position(ofTick: Int(saturating: ticks.rounded(.down)))
        return "\(position.bar + 1):\(position.beat + 1):\(position.tick)"
    }

    /// How positions are returned: all three forms.
    static func positionJSON(seconds: Double, in state: ProjectState) -> [String: Any] {
        let ticks = ticks(seconds: seconds, in: state)
        return [
            "sec": (seconds * 1000).rounded() / 1000,
            "beat": (ticks / Double(MIDITiming.ticksPerBeat) * 1000).rounded() / 1000,
            "bbt": bbtText(ticks: ticks, in: state),
        ]
    }

    static func positionJSON(ticks: Int, in state: ProjectState) -> [String: Any] {
        positionJSON(seconds: seconds(ticks: Double(ticks), in: state), in: state)
    }

    // MARK: Gain

    /// dB of a linear gain, -inf for silence (rounded to 0.01 dB).
    static func decibels(_ gain: Float) -> Double {
        guard gain > 0 else { return -.infinity }
        return (20.0 * log10(Double(gain)) * 100).rounded() / 100
    }

    static func gain(decibels: Double) -> Float {
        decibels == -.infinity ? 0 : Float(pow(10.0, decibels / 20.0))
    }

    /// A dB parameter: a number or "-inf".
    static func decibels(_ params: ControlParams, _ key: String) throws -> Double? {
        guard let value = params.raw(key) else { return nil }
        if let text = value as? String, ["-inf", "-infinity", "-∞"].contains(text.lowercased()) { return -.infinity }
        guard let number = try params.double(key), number.isFinite else {
            throw ControlError.invalid(key, "a level in dB (a number or \"-inf\")")
        }
        return number
    }
}

/// Finding tracks, FX channels and folders from what a command was given.
@MainActor
enum ControlReferences {
    /// Tracks in arranger order (folder rows left out), as numbered by
    /// `"track": 3`.
    static func arrangerTracks(_ state: ProjectState) -> [AudioTrack] {
        state.rows.compactMap { row in
            // Takes are not tracks here: they go by "track" and "take".
            if case .track(let track) = row, track.kind != .take { return track }
            return nil
        }
    }

    static func folders(_ state: ProjectState) -> [TrackFolder] {
        state.rows.compactMap { row in
            if case .folder(let folder) = row { return folder }
            return nil
        }
    }

    /// A track by ID, arranger index (1-based) or exact name. Mixer-only
    /// channels (buses, instrument outputs) are found by ID or name.
    static func track(_ value: Any, in state: ProjectState, field: String = "track") throws -> AudioTrack {
        let arranger = arrangerTracks(state)
        if let number = value as? NSNumber, !ControlParams.isBool(number) {
            let index = number.intValue
            guard Double(index) == number.doubleValue, index >= 1, index <= arranger.count else {
                throw ControlError(.notFound, "No track number \(number) (there are \(arranger.count) tracks, numbered from 1).", field: field)
            }
            return arranger[index - 1]
        }
        guard let text = value as? String else {
            throw ControlError.invalid(field, "a track ID, number (from 1) or name")
        }
        if let id = UUID(uuidString: text) {
            guard let track = state.tracks.first(where: { $0.id == id && $0.kind != .take }) else {
                throw ControlError(.notFound, "No track with ID \(text).", field: field)
            }
            return track
        }
        if let index = Int(text), index >= 1, index <= arranger.count {
            return arranger[index - 1]
        }
        let matches = state.tracks.filter { $0.name == text && $0.kind != .take }
        if matches.count == 1 { return matches[0] }
        if matches.isEmpty {
            throw ControlError(
                .notFound,
                "No track named \"\(text)\".",
                field: field,
                data: ["tracks": arranger.map(\.name)]
            )
        }
        throw ControlError(
            .invalidParams,
            "Several tracks are named \"\(text)\"; give the ID or number instead.",
            field: field,
            data: ["candidates": matches.map { match -> [String: Any] in
                ["id": match.id.uuidString, "index": arrangerIndex(of: match, in: state) as Any]
            }]
        )
    }

    static func track(_ params: ControlParams, _ key: String = "track", in state: ProjectState) throws -> AudioTrack {
        guard let value = params.raw(key) else { throw ControlError.missing(key) }
        return try track(value, in: state, field: key)
    }

    /// The take named by "take" (its number) of the track named by "track".
    static func take(_ params: ControlParams, _ key: String = "take", in state: ProjectState) throws -> AudioTrack {
        guard params.has(key) else { throw ControlError.missing(key) }
        return try take(params, key, of: try track(params, in: state), in: state)
    }

    static func take(_ params: ControlParams, _ key: String, of parent: AudioTrack, in state: ProjectState) throws -> AudioTrack {
        guard parent.hasTakes else {
            throw ControlError(.invalidParams, "Track \"\(parent.name)\" is not in take mode.", field: "track", hint: "take.enable turns it on.")
        }
        guard let number = try params.int(key) else { throw ControlError.missing(key) }
        let takes = state.takes(of: parent)
        guard let take = takes.first(where: { $0.takeNumber == number }) else {
            throw ControlError(.notFound, "Track \"\(parent.name)\" has no take \(number).", field: key,
                               data: ["takes": takes.map(\.takeNumber)])
        }
        return take
    }

    /// 1-based arranger index, nil for mixer-only channels.
    static func arrangerIndex(of track: AudioTrack, in state: ProjectState) -> Int? {
        arrangerTracks(state).firstIndex { $0 === track }.map { $0 + 1 }
    }

    /// An FX channel by ID, number (1-based) or name.
    static func fxChannel(_ value: Any, in state: ProjectState, field: String = "fx") throws -> FXChannel {
        let channels = state.fxChannels
        if let number = value as? NSNumber, !ControlParams.isBool(number) {
            let index = number.intValue
            guard index >= 1, index <= channels.count else {
                throw ControlError(.notFound, "No FX channel number \(number) (there are \(channels.count)).", field: field)
            }
            return channels[index - 1]
        }
        guard let text = value as? String else {
            throw ControlError.invalid(field, "an FX channel ID, number (from 1) or name")
        }
        if let id = UUID(uuidString: text), let channel = channels.first(where: { $0.id == id }) {
            return channel
        }
        if let channel = channels.first(where: { $0.name == text }) {
            return channel
        }
        throw ControlError(.notFound, "No FX channel \"\(text)\".", field: field, data: ["fx": channels.map(\.name)])
    }

    /// A folder by ID, number (1-based, top to bottom) or exact name.
    static func folder(_ value: Any, in state: ProjectState, field: String = "folder") throws -> TrackFolder {
        let folders = folders(state)
        if let number = value as? NSNumber, !ControlParams.isBool(number) {
            let index = number.intValue
            guard index >= 1, index <= folders.count else {
                throw ControlError(.notFound, "No folder number \(number) (there are \(folders.count)).", field: field)
            }
            return folders[index - 1]
        }
        guard let text = value as? String else {
            throw ControlError.invalid(field, "a folder ID, number (from 1) or name")
        }
        if let id = UUID(uuidString: text), let folder = folders.first(where: { $0.id == id }) { return folder }
        if let folder = folders.first(where: { $0.name == text }) { return folder }
        throw ControlError(.notFound, "No folder \"\(text)\".", field: field, data: ["folders": folders.map(\.name)])
    }

    /// A bus by ID or exact name.
    static func bus(_ value: Any, in state: ProjectState, field: String = "bus") throws -> AudioTrack {
        guard let text = value as? String else { throw ControlError.invalid(field, "a bus ID or name") }
        let buses = state.buses
        if let id = UUID(uuidString: text), let bus = buses.first(where: { $0.id == id }) { return bus }
        if let bus = buses.first(where: { $0.name == text }) { return bus }
        throw ControlError(.notFound, "No bus \"\(text)\".", field: field, data: ["buses": buses.map(\.name)])
    }

    /// A plug-in from a list by exact name, by name without the vendor
    /// ("Vendor: Bass" → "Bass"), or by a unique case-insensitive part.
    static func plugin(_ text: String, in list: [TrackPluginDescriptor], kindName: String, field: String) throws -> TrackPluginDescriptor {
        if let exact = list.first(where: { $0.name == text }) { return exact }
        let lowered = text.lowercased()
        let short = list.filter { ProjectState.trackName(forInstrument: $0).lowercased() == lowered || $0.name.lowercased() == lowered }
        if short.count == 1 { return short[0] }
        let partial = list.filter { $0.name.lowercased().contains(lowered) }
        if partial.count == 1 { return partial[0] }
        let candidates = (short.isEmpty ? partial : short).map(\.name)
        if candidates.isEmpty {
            throw ControlError(.notFound, "No \(kindName) named \"\(text)\".", field: field,
                               hint: "plugin.list_available lists them.")
        }
        throw ControlError(.invalidParams, "Several \(kindName)s match \"\(text)\"; give the full name.", field: field,
                           data: ["candidates": Array(candidates.prefix(20))])
    }
}

/// Colors: "#RRGGBB" or a few names.
enum ControlColors {
    static let named: [String: (Double, Double, Double)] = [
        "red": (0.90, 0.30, 0.30), "orange": (1.00, 0.65, 0.15), "yellow": (0.95, 0.85, 0.25),
        "green": (0.25, 0.85, 0.60), "cyan": (0.35, 0.80, 0.95), "blue": (0.20, 0.60, 1.00),
        "purple": (0.70, 0.45, 0.95), "pink": (0.95, 0.50, 0.75), "gray": (0.60, 0.62, 0.66),
    ]

    static func color(_ params: ControlParams, _ key: String) throws -> Color? {
        guard let text = try params.string(key)?.trimmingCharacters(in: .whitespaces).lowercased() else { return nil }
        if let rgb = named[text] { return Color(red: rgb.0, green: rgb.1, blue: rgb.2) }
        let hex = text.hasPrefix("#") ? String(text.dropFirst()) : text
        guard hex.count == 6, let value = Int(hex, radix: 16) else {
            throw ControlError.invalid(key, "\"#RRGGBB\" or one of \(named.keys.sorted().joined(separator: ", "))")
        }
        return Color(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }
}
