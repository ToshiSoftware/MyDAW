import AudioToolbox
import Foundation
#if canImport(MyPlugInCore)
import MyPlugInCore
#endif

/// The kinds of room. The raw value is saved in projects.
public enum AmbientType: Int, CaseIterable, Sendable {
    case booth = 0
    case studio = 1
    case wood = 2
    case stone = 3

    public var displayName: String {
        switch self {
        case .booth: return "BOOTH"
        case .studio: return "STUDIO"
        case .wood: return "WOOD"
        case .stone: return "STONE"
        }
    }
}

/// MyAmbient's controls. The raw value is the AU parameter address and the
/// identifier the key in saved projects, so neither may ever change.
public enum AmbientParameter: Int, CaseIterable, Sendable, MyFXParameter {
    case type = 0
    case size = 1
    case mic = 2
    case decay = 10
    case tone = 11
    case lowCut = 12
    case width = 13
    case room = 20
    case roomOnly = 21

    /// One more than the largest address, for arrays indexed by address.
    public static let addressCount = 22

    public var identifier: String {
        switch self {
        case .type: return "type"
        case .size: return "size"
        case .mic: return "mic"
        case .decay: return "decay"
        case .tone: return "tone"
        case .lowCut: return "low_cut"
        case .width: return "width"
        case .room: return "room"
        case .roomOnly: return "room_only"
        }
    }

    public var displayName: String {
        switch self {
        case .type: return "TYPE"
        case .size: return "SIZE"
        case .mic: return "MIC"
        case .decay: return "DECAY"
        case .tone: return "TONE"
        case .lowCut: return "LOW CUT"
        case .width: return "WIDTH"
        case .room: return "ROOM"
        case .roomOnly: return "ROOM ONLY"
        }
    }

    public var hostName: String {
        switch self {
        case .type: return "Room Type"
        case .size: return "Size"
        case .mic: return "Mic Distance"
        case .decay: return "Decay"
        case .tone: return "Tone"
        case .lowCut: return "Low Cut"
        case .width: return "Width"
        case .room: return "Room Level"
        case .roomOnly: return "Room Only"
        }
    }

    public var range: ClosedRange<Float> {
        switch self {
        case .type: return 0...Float(AmbientType.allCases.count - 1)
        case .size, .mic, .width: return 0...100
        case .decay: return 50...200
        case .tone: return -100...100
        case .lowCut: return 20...500
        case .room: return -40...0
        case .roomOnly: return 0...1
        }
    }

    public var defaultValue: Float {
        switch self {
        case .type: return Float(AmbientType.studio.rawValue)
        case .size: return 40
        case .mic: return 30
        case .decay, .width: return 100
        case .tone: return 0
        case .lowCut: return 120
        case .room: return -14
        case .roomOnly: return 0
        }
    }

    public var unit: AudioUnitParameterUnit {
        switch self {
        case .type: return .indexed
        case .size, .mic, .decay, .width: return .percent
        case .tone: return .generic
        case .lowCut: return .hertz
        case .room: return .decibels
        case .roomOnly: return .boolean
        }
    }

    public var flags: AudioUnitParameterOptions {
        switch self {
        case .type, .roomOnly: return []
        case .lowCut: return [.flag_CanRamp, .flag_DisplayLogarithmic]
        default: return [.flag_CanRamp]
        }
    }

    public var valueStrings: [String]? {
        self == .type ? AmbientType.allCases.map(\.displayName) : nil
    }

    /// ROOM and LOW CUT are off at the bottom of their ranges.
    public func isOff(_ value: Float) -> Bool {
        (self == .room || self == .lowCut) && value <= range.lowerBound
    }

    public func clamped(_ value: Float) -> Float {
        guard value.isFinite else { return defaultValue }
        let inRange = min(max(value, range.lowerBound), range.upperBound)
        return self == .type || self == .roomOnly ? inRange.rounded() : inRange
    }

    public func displayString(for value: Float) -> String {
        if isOff(value) { return "OFF" }
        switch self {
        case .type: return valueStrings?[Int(clamped(value))] ?? ""
        case .size, .mic: return String(format: "%.0f", value)
        case .decay, .width: return String(format: "%.0f%%", value)
        case .tone: return abs(value) < 0.5 ? "0" : String(format: "%+.0f", value)
        case .lowCut: return String(format: "%.0f Hz", value)
        case .room: return String(format: "%.1f dB", value)
        case .roomOnly: return value >= 0.5 ? "On" : "Off"
        }
    }

    public func value(fromDisplayString string: String) -> Float? {
        let trimmed = string.trimmingCharacters(in: .whitespaces).lowercased()
        if let index = valueStrings?.firstIndex(where: { $0.lowercased() == trimmed }) { return Float(index) }
        if trimmed == "off" { return range.lowerBound }
        if trimmed == "on" { return range.upperBound }
        return Float(trimmed.prefix { "0123456789.-+".contains($0) }).map(clamped)
    }
}
