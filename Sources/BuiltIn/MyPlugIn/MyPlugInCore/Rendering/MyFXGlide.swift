import Foundation

/// A value that follows its target with a one-pole glide and settles on it
/// exactly. Double, because a Float glide stalls short of its target: near
/// 1 the last steps round to nothing.
public struct MyFXGlide {
    public private(set) var value: Double

    public init(_ value: Double = 0) {
        self.value = value
    }

    /// Coefficient per sample for a time constant (0 s = at once).
    public static func coefficient(seconds: Double, sampleRate: Double) -> Double {
        seconds > 0 ? 1 - exp(-1 / (seconds * sampleRate)) : 1
    }

    public mutating func jump(to target: Double) {
        value = target
    }

    @inline(__always)
    public mutating func step(to target: Double, _ coefficient: Double) {
        guard value != target else { return }
        value += (target - value) * coefficient
        if abs(target - value) < 1e-6 { value = target }
    }
}

/// A 0 ... 1 mix that moves in equal steps (bypass and switch crossfades).
public struct MyFXFade {
    public private(set) var value: Float

    public init(_ value: Float = 0) {
        self.value = value
    }

    public mutating func jump(to isOn: Bool) {
        value = isOn ? 1 : 0
    }

    @inline(__always)
    public mutating func step(to isOn: Bool, _ amount: Float) {
        if isOn {
            if value < 1 { value = min(1, value + amount) }
        } else if value > 0 {
            value = max(0, value - amount)
        }
    }
}
