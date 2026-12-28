import Foundation

/// The static curve in dB, shared by the kernel and the graph:
///
///     input >= THRESH   unchanged
///     below             turned down by (THRESH - input)(RATIO - 1),
///                       at most RANGE
struct ExpanderCurve: Equatable {
    var threshold: Double
    var ratio: Double
    /// Most negative gain (<= 0).
    var range: Double

    /// Gain (<= 0) for a level.
    @inline(__always)
    func gain(at level: Double) -> Double {
        level >= threshold ? 0 : max((level - threshold) * (ratio - 1), range)
    }

    func output(at level: Double) -> Double {
        level + gain(at: level)
    }

    /// The level at which RANGE is reached; nil when nothing is turned down.
    var floorLevel: Double? {
        ratio > 1 && range < 0 ? threshold + range / (ratio - 1) : nil
    }

    /// RATIO and RANGE that put the lower corner at `level`, `output`.
    static func settings(cornerAt level: Double, output: Double, threshold: Double) -> (ratio: Double, range: Double) {
        let range = min(0, output - level)
        let distance = max(threshold - level, 0.01)
        return (1 - range / distance, range)
    }
}
