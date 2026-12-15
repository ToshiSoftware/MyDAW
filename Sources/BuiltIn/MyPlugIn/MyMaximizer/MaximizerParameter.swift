import AudioToolbox
import Foundation
#if canImport(MyPlugInCore)
import MyPlugInCore
#endif

/// MyMaximizer's controls. The raw value is the AU parameter address, so it
/// must never change once projects have been saved. Gaps leave room for
/// later controls next to their section (11 and 21 stay unused: the UPWARD
/// threshold is fixed, and there is no true peak). Cases are in fader order;
/// MODERN shows CHARACTER in place of ATTACK and RELEASE.
public enum MaximizerParameter: Int, CaseIterable, Sendable, MyFXParameter {
    /// 0 = CLASSIC, 1 = MODERN. States saved before it existed are CLASSIC
    /// (MyMaximizerAudioUnit.fullState).
    case mode = 1
    case inputGain = 0
    case upward = 10
    case threshold = 22
    case character = 24
    case attack = 31
    case release = 30
    case outputLevel = 20

    /// Size of an array indexed by raw value.
    static let addressCount = 32

    public var identifier: String {
        switch self {
        case .mode: return "mode"
        case .inputGain: return "input_gain"
        case .upward: return "upward"
        case .threshold: return "threshold"
        case .character: return "character"
        case .attack: return "attack"
        case .release: return "release"
        case .outputLevel: return "output_level"
        }
    }

    public var displayName: String {
        switch self {
        case .mode: return "MODE"
        case .inputGain: return "INPUT"
        case .upward: return "UPWARD"
        case .threshold: return "THRESH"
        case .character: return "CHAR"
        case .attack: return "ATTACK"
        case .release: return "RELEASE"
        case .outputLevel: return "OUTPUT"
        }
    }

    public var hostName: String {
        switch self {
        case .mode: return "Mode"
        case .inputGain: return "Input Gain"
        case .upward: return "Upward Compress"
        case .threshold: return "Threshold"
        case .character: return "Character"
        case .attack: return "Attack"
        case .release: return "Release"
        case .outputLevel: return "Output Level"
        }
    }

    public var range: ClosedRange<Float> {
        switch self {
        case .mode: return 0...1
        case .inputGain: return -12...24
        case .upward: return 0...9
        case .threshold: return -30...0
        case .character: return 0...10
        case .attack: return 0...10
        case .release: return 10...500
        case .outputLevel: return -12...0
        }
    }

    public var defaultValue: Float {
        switch self {
        case .mode: return 1
        case .inputGain: return 0
        case .upward: return 2
        case .threshold: return -0.1
        case .character: return 4
        case .attack: return 0
        case .release: return 50
        case .outputLevel: return -0.1
        }
    }

    public var unit: AudioUnitParameterUnit {
        switch self {
        case .attack, .release: return .milliseconds
        case .mode: return .indexed
        case .character: return .generic
        default: return .decibels
        }
    }

    static let modeNames = ["CLASSIC", "MODERN"]

    public var flags: AudioUnitParameterOptions {
        self == .mode ? [] : [.flag_CanRamp]
    }

    public var valueStrings: [String]? {
        self == .mode ? Self.modeNames : nil
    }

    public func displayString(for value: Float) -> String {
        switch self {
        case .mode: return Self.modeNames[value >= 0.5 ? 1 : 0]
        case .character: return String(format: "%.1f", value)
        case .attack: return String(format: "%.1f ms", value)
        case .release: return String(format: "%.0f ms", value)
        case .inputGain, .upward: return String(format: "%+.1f dB", value)
        case .threshold, .outputLevel: return String(format: "%.1f dB", value)
        }
    }

    public func value(fromDisplayString string: String) -> Float? {
        if self == .mode, let index = Self.modeNames.firstIndex(of: string.uppercased()) { return Float(index) }
        let number = string.trimmingCharacters(in: .whitespaces).prefix { "0123456789.-+".contains($0) }
        return Float(number).map(clamped)
    }
}
