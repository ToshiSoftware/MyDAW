import Foundation

/// One 2x step up and one down through linear-phase half-band filters.
/// Every second tap of a half-band filter is zero but the centre (0.5), so
/// each step is one short FIR and one plain delay.
final class OverDriveHalfBand {
    /// Taps in all: 4 * half - 1, with a delay of 2 * half - 1 at the high rate.
    private let half: Int
    /// The non-zero taps without the centre (2 * half of them).
    private let taps: UnsafeMutablePointer<Float>
    /// Histories, each written twice so a read never wraps.
    private let upHistory: UnsafeMutablePointer<Float>
    private let downHistory: UnsafeMutablePointer<Float>
    private let oddHistory: UnsafeMutablePointer<Float>
    private var upIndex = 0
    private var downIndex = 0

    private var length: Int { 2 * half }

    /// Kaiser window with about 80 dB of rejection.
    init(half: Int) {
        self.half = half
        taps = .allocate(capacity: 2 * half)
        upHistory = .allocate(capacity: 4 * half)
        downHistory = .allocate(capacity: 4 * half)
        oddHistory = .allocate(capacity: 4 * half)
        let centre = Double(2 * half - 1)
        var values = [Double]()
        for index in 0..<(2 * half) {
            let offset = Double(2 * index) - centre
            let position = offset / centre
            let window = Self.bessel(7.857 * max(0, 1 - position * position).squareRoot()) / Self.bessel(7.857)
            values.append(sin(.pi * offset / 2) / (.pi * offset) * window)
        }
        let sum = values.reduce(0, +)
        for index in values.indices { taps[index] = Float(values[index] * 0.5 / sum) }
        reset()
    }

    deinit {
        taps.deallocate()
        upHistory.deallocate()
        downHistory.deallocate()
        oddHistory.deallocate()
    }

    func reset() {
        upHistory.update(repeating: 0, count: 2 * length)
        downHistory.update(repeating: 0, count: 2 * length)
        oddHistory.update(repeating: 0, count: 2 * length)
        upIndex = 0
        downIndex = 0
    }

    /// One sample in, two out (the even one first).
    @inline(__always)
    func up(_ x: Float) -> (Float, Float) {
        upIndex = upIndex == 0 ? length - 1 : upIndex - 1
        upHistory[upIndex] = x
        upHistory[upIndex + length] = x
        let recent = upHistory + upIndex
        return (2 * convolve(recent), recent[half - 1])
    }

    /// Two samples in, one out.
    @inline(__always)
    func down(_ even: Float, _ odd: Float) -> Float {
        downIndex = downIndex == 0 ? length - 1 : downIndex - 1
        downHistory[downIndex] = even
        downHistory[downIndex + length] = even
        oddHistory[downIndex] = odd
        oddHistory[downIndex + length] = odd
        return convolve(downHistory + downIndex) + 0.5 * oddHistory[downIndex + half]
    }

    /// Newest sample first; the taps are symmetric.
    @inline(__always)
    private func convolve(_ recent: UnsafeMutablePointer<Float>) -> Float {
        var sum: Float = 0
        for index in 0..<half {
            sum += taps[index] * (recent[index] + recent[length - 1 - index])
        }
        return sum
    }

    /// Modified Bessel function of the first kind, order 0.
    private static func bessel(_ x: Double) -> Double {
        var sum = 1.0
        var term = 1.0
        for k in 1..<40 {
            term *= (x / 2 / Double(k)) * (x / 2 / Double(k))
            sum += term
        }
        return sum
    }
}

/// Runs a memoryless function at four times the sample rate, so that the
/// harmonics it makes do not fold back as audible noise. One channel.
final class OverDriveOversampler {
    /// Samples the output lags the input: 31 from the first step, 5.5 from
    /// the second, and half a sample added to make it whole.
    static let latency = 37

    private let outer = OverDriveHalfBand(half: 16)
    private let inner = OverDriveHalfBand(half: 6)
    private var pending: Float = 0

    func reset() {
        outer.reset()
        inner.reset()
        pending = 0
    }

    @inline(__always)
    func process(_ x: Float, _ shape: OverDriveShaper) -> Float {
        let (a, b) = outer.up(x)
        let (a0, a1) = inner.up(a)
        let first = inner.down(shape(a0), shape(a1))
        let (b0, b1) = inner.up(b)
        let second = inner.down(shape(b0), shape(b1))
        // One sample later at twice the rate (half a sample in all).
        let out = outer.down(pending, first)
        pending = second
        return out
    }
}
