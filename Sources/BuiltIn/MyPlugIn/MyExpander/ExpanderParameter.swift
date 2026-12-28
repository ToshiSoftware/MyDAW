import AudioToolbox
import Foundation
#if canImport(MyPlugInCore)
import MyPlugInCore
#endif

/// MyExpander's controls. The raw value is the AU parameter address and the
/// identifier the key in saved projects, so neither may ever change.
public enum ExpanderParameter: Int, CaseIterable, Sendable, MyFXParameter {
    case threshold = 0
    case ratio = 1
    case range = 2
    case attack = 10
    case hold = 11
    case release = 12
    case lookAhead = 20

    /// One more than the largest address, for arrays indexed by address.
    public static let addressCount = 21

    public var identifier: String {
        switch self {
        case .threshold: return "threshold"
        case .ratio: return "ratio"
        case .range: return "range"
        case .attack: return "attack"
        case .hold: return "hold"
        case .release: return "release"
        case .lookAhead: return "look_ahead"
        }
    }

    public var displayName: String {
        switch self {
        case .threshold: return "THRESH"
        case .ratio: return "RATIO"
        case .range: return "RANGE"
        case .attack: return "ATTACK"
        case .hold: return "HOLD"
        case .release: return "RELEASE"
        case .lookAhead: return "LOOK AHEAD"
        }
    }

    public var hostName: String {
        switch self {
        case .threshold: return "Threshold"
        case .ratio: return "Ratio"
        case .range: return "Range"
        case .attack: return "Attack"
        case .hold: return "Hold"
        case .release: return "Release"
        case .lookAhead: return "Look Ahead"
        }
    }

    public var range: ClosedRange<Float> {
        switch self {
        case .threshold, .range: return -80...0
        case .ratio: return 1...20
        case .attack: return 0.1...100
        case .hold: return 0...500
        case .release: return 5...2_000
        case .lookAhead: return 0...1
        }
    }

    public var defaultValue: Float {
        switch self {
        case .threshold: return -45
        case .ratio: return 5
        case .range: return -30
        case .attack: return 0.5
        case .hold: return 50
        case .release: return 250
        case .lookAhead: return 1
        }
    }

    public var unit: AudioUnitParameterUnit {
        switch self {
        case .threshold, .range: return .decibels
        case .ratio: return .ratio
        case .attack, .hold, .release: return .milliseconds
        case .lookAhead: return .boolean
        }
    }

    public var flags: AudioUnitParameterOptions {
        switch self {
        case .lookAhead: return []
        case .ratio, .attack, .release: return [.flag_CanRamp, .flag_DisplayLogarithmic]
        default: return [.flag_CanRamp]
        }
    }

    public func clamped(_ value: Float) -> Float {
        guard value.isFinite else { return defaultValue }
        let inRange = min(max(value, range.lowerBound), range.upperBound)
        return self == .lookAhead ? inRange.rounded() : inRange
    }

    public func displayString(for value: Float) -> String {
        switch self {
        case .threshold, .range: return String(format: "%.1f dB", value)
        case .ratio: return String(format: "1:%.1f", value)
        case .attack, .hold, .release: return String(format: value < 10 ? "%.1f ms" : "%.0f ms", value)
        case .lookAhead: return value >= 0.5 ? "On" : "Off"
        }
    }

    /// Parses what `displayString` produces; a ratio also as a bare "5".
    public func value(fromDisplayString string: String) -> Float? {
        var trimmed = string.trimmingCharacters(in: .whitespaces).lowercased()
        if self == .lookAhead {
            if trimmed == "on" { return 1 }
            if trimmed == "off" { return 0 }
        }
        if self == .ratio, let colon = trimmed.firstIndex(of: ":") {
            trimmed = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return Float(trimmed.prefix { "0123456789.-+".contains($0) }).map(clamped)
    }
}
