import AudioToolbox
import Foundation
#if canImport(MyPlugInCore)
import MyPlugInCore
#endif

/// MyOverDrive's controls. The raw value is the AU parameter address and
/// the identifier the key in saved projects, so neither may ever change.
public enum OverDriveParameter: Int, CaseIterable, Sendable, MyFXParameter {
    case gain = 0
    case threshold = 1
    /// Clip type: 0 % hard ... 100 % soft.
    case softness = 2
    case asymmetry = 3
    case crushOn = 10
    case crushBits = 11
    case crushRate = 12
    case lowCut = 20
    case tone = 21
    case level = 30
    case mix = 31

    /// One more than the largest address, for arrays indexed by address.
    public static let addressCount = 32

    public var identifier: String {
        switch self {
        case .gain: return "gain"
        case .threshold: return "threshold"
        case .softness: return "softness"
        case .asymmetry: return "asymmetry"
        case .crushOn: return "crush_on"
        case .crushBits: return "crush_bits"
        case .crushRate: return "crush_rate"
        case .lowCut: return "low_cut"
        case .tone: return "tone"
        case .level: return "level"
        case .mix: return "mix"
        }
    }

    public var displayName: String {
        switch self {
        case .gain: return "GAIN"
        case .threshold: return "THRESH"
        case .softness: return "SOFT"
        case .asymmetry: return "ASYM"
        case .crushOn: return "CRUSH"
        case .crushBits: return "BITS"
        case .crushRate: return "RATE"
        case .lowCut: return "LOW CUT"
        case .tone: return "TONE"
        case .level: return "LEVEL"
        case .mix: return "MIX"
        }
    }

    public var hostName: String {
        switch self {
        case .gain: return "Gain"
        case .threshold: return "Clip Threshold"
        case .softness: return "Clip Softness"
        case .asymmetry: return "Asymmetry"
        case .crushOn: return "Bit Crush On"
        case .crushBits: return "Bit Crush Bits"
        case .crushRate: return "Bit Crush Rate"
        case .lowCut: return "Low Cut"
        case .tone: return "Tone"
        case .level: return "Level"
        case .mix: return "Mix"
        }
    }

    public var range: ClosedRange<Float> {
        switch self {
        case .gain: return 0...36
        case .threshold: return -24...0
        case .softness, .asymmetry, .mix: return 0...100
        case .crushOn: return 0...1
        case .crushBits: return 2...16
        case .crushRate: return 1_000...48_000
        case .lowCut: return 20...500
        case .tone: return 1_000...20_000
        case .level: return -24...24
        }
    }

    public var defaultValue: Float {
        switch self {
        case .gain: return 12
        case .threshold: return -12
        case .softness, .mix: return 100
        case .asymmetry, .crushOn, .level: return 0
        case .crushBits: return 8
        case .crushRate: return 12_000
        case .lowCut: return 20
        case .tone: return 20_000
        }
    }

    public var unit: AudioUnitParameterUnit {
        switch self {
        case .gain, .threshold, .level: return .decibels
        case .softness, .asymmetry, .mix: return .percent
        case .crushOn: return .boolean
        case .crushBits: return .generic
        case .crushRate, .lowCut, .tone: return .hertz
        }
    }

    /// Hertz parameters are logarithmic.
    var isLogarithmic: Bool { unit == .hertz }
    private var isStepped: Bool { self == .crushOn || self == .crushBits }

    public var flags: AudioUnitParameterOptions {
        if isStepped { return [] }
        return isLogarithmic ? [.flag_CanRamp, .flag_DisplayLogarithmic] : [.flag_CanRamp]
    }

    /// LOW CUT at its lowest and TONE at its highest are not computed.
    func isOff(_ value: Float) -> Bool {
        switch self {
        case .lowCut: return value <= range.lowerBound
        case .tone: return value >= range.upperBound
        default: return false
        }
    }

    public func clamped(_ value: Float) -> Float {
        guard value.isFinite else { return defaultValue }
        let inRange = min(max(value, range.lowerBound), range.upperBound)
        return isStepped ? inRange.rounded() : inRange
    }

    public func displayString(for value: Float) -> String {
        if isOff(value) { return "OFF" }
        switch self {
        case .gain, .level: return String(format: "%+.1f dB", value)
        case .threshold: return String(format: "%.1f dB", value)
        case .softness:
            if value < 0.5 { return "HARD" }
            return value > 99.5 ? "SOFT" : String(format: "%.0f%%", value)
        case .asymmetry, .mix: return String(format: "%.0f%%", value)
        case .crushOn: return value >= 0.5 ? "On" : "Off"
        case .crushBits: return String(format: "%.0f bit", value)
        case .crushRate, .lowCut, .tone:
            if value < 1_000 { return String(format: "%.0f Hz", value) }
            return String(format: value < 10_000 ? "%.2fk" : "%.1fk", value / 1_000)
        }
    }

    /// Parses what `displayString` produces; "8k" is 8000 Hz, and for RATE
    /// and TONE a bare number below 100 is kHz.
    public func value(fromDisplayString string: String) -> Float? {
        let trimmed = string.trimmingCharacters(in: .whitespaces).lowercased()
        switch (self, trimmed) {
        case (.softness, "hard"), (.crushOn, "off"): return 0
        case (.softness, "soft"): return 100
        case (.crushOn, "on"): return 1
        case (.lowCut, "off"): return range.lowerBound
        case (.tone, "off"): return range.upperBound
        default: break
        }
        let number = trimmed.prefix { "0123456789.-+".contains($0) }
        guard var parsed = Float(number) else { return nil }
        if isLogarithmic {
            let hasKilo = trimmed.dropFirst(number.count).trimmingCharacters(in: .whitespaces).hasPrefix("k")
            if hasKilo || (self != .lowCut && parsed < 100) { parsed *= 1_000 }
        }
        return clamped(parsed)
    }
}
