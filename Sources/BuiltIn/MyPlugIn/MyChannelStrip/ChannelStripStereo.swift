import Foundation

/// What the STEREO section is set to. PHASE L and R mean the channels
/// before SWAP.
struct ChannelStripStereoSettings: Equatable {
    var invertsLeft = false
    var invertsRight = false
    var swaps = false
    /// 0 = mono, 1 = as it comes in, 2 = the side doubled.
    var width: Float = 1
}

/// Polarity, L/R swap and width as one 2 x 2 matrix, whose gliding
/// coefficients keep every change free of clicks:
///
/// (Double, so that a glide ends exactly on its target.)
///
///     left'  = ll · left + lr · right
///     right' = rl · left + rr · right
///
/// At rest on the identity it computes nothing. Render thread only.
struct ChannelStripStereo {
    struct Matrix: Equatable {
        var ll: Double = 1
        var lr: Double = 0
        var rl: Double = 0
        var rr: Double = 1

        static let identity = Matrix()

        init() {}

        /// Mono has only the left channel's polarity.
        init(_ settings: ChannelStripStereoSettings, isStereo: Bool) {
            let left: Double = settings.invertsLeft ? -1 : 1
            guard isStereo else {
                ll = left
                return
            }
            let right: Double = settings.invertsRight ? -1 : 1
            let same = (1 + Double(settings.width)) / 2
            let other = (1 - Double(settings.width)) / 2
            if settings.swaps {
                ll = other * left
                lr = same * right
                rl = same * left
                rr = other * right
            } else {
                ll = same * left
                lr = other * right
                rl = other * left
                rr = same * right
            }
        }

        func isClose(to other: Matrix) -> Bool {
            max(abs(ll - other.ll), abs(lr - other.lr), abs(rl - other.rl), abs(rr - other.rr)) < 1e-6
        }
    }

    private(set) var matrix = Matrix.identity
    /// The next block starts at its settings instead of gliding there.
    private var jumps = true

    var isActive: Bool { matrix != .identity }

    mutating func reset() {
        jumps = true
    }

    /// `smoothing`: one-pole coefficient per sample.
    @inline(__always)
    mutating func process(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>?, _ count: Int,
                          settings: ChannelStripStereoSettings, smoothing: Double) {
        let target = Matrix(settings, isStereo: right != nil)
        if jumps {
            matrix = target
            jumps = false
        }
        guard matrix != .identity || target != .identity else { return }
        var m = matrix
        let glides = m != target
        for i in 0..<count {
            if glides {
                m.ll += (target.ll - m.ll) * smoothing
                m.lr += (target.lr - m.lr) * smoothing
                m.rl += (target.rl - m.rl) * smoothing
                m.rr += (target.rr - m.rr) * smoothing
            }
            let l = Double(left[i])
            if let right {
                let r = Double(right[i])
                left[i] = Float(m.ll * l + m.lr * r)
                right[i] = Float(m.rl * l + m.rr * r)
            } else {
                left[i] = Float(m.ll * l)
            }
        }
        // Settle exactly, so the identity stops costing anything.
        if glides && m.isClose(to: target) { m = target }
        matrix = m
    }
}
