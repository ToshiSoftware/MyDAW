import Foundation

/// The clipper, shared by the kernel and the picture. Below the knee the
/// input passes unchanged; above it bends towards the ceiling with a tanh
/// (at SOFT 0 it stops dead). The slope is continuous and the output never
/// passes the ceiling.
struct OverDriveShaper: Equatable {
    /// How far ASYM 100 % lowers the negative ceiling.
    static let deepestAsymmetry: Float = 0.7

    private(set) var ceiling: Float
    private(set) var negativeCeiling: Float
    private let straight: Float

    /// `ceiling` linear; `softness` and `asymmetry` 0 ... 1.
    @inline(__always)
    init(ceiling: Float, softness: Float, asymmetry: Float) {
        self.ceiling = ceiling
        negativeCeiling = ceiling * (1 - Self.deepestAsymmetry * asymmetry)
        straight = 1 - softness
    }

    @inline(__always)
    func callAsFunction(_ x: Float) -> Float {
        x >= 0 ? bend(x, ceiling) : -bend(-x, negativeCeiling)
    }

    @inline(__always)
    private func bend(_ x: Float, _ top: Float) -> Float {
        let knee = top * straight
        if x <= knee { return x }
        let room = top - knee
        return room > 1e-6 * top ? min(knee + room * tanh((x - knee) / room), top) : top
    }
}

/// Bit depth: 2^(bits-1) - 1 steps on each side of zero, up to the ceiling,
/// so silence stays silent and lowering THRESH costs no steps.
struct OverDriveQuantizer: Equatable {
    private let steps: Float

    init(bits: Int) {
        steps = Float((1 << (max(bits, 2) - 1)) - 1)
    }

    @inline(__always)
    func callAsFunction(_ x: Float, ceiling: Float) -> Float {
        let level = (x / ceiling * steps).rounded()
        return min(max(level, -steps), steps) / steps * ceiling
    }
}
