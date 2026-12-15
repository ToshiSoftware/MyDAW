import Foundation

/// Running maximum over the last `window` + 1 values (monotonic deque,
/// O(1) per value). Shared by MODERN's two stages.
struct MaximizerSlidingMaximum {
    private var values: [Float] = [0]
    private var times: [Int] = [0]
    private var head = 0
    private var count = 0
    private var time = 0
    private(set) var window = 0

    /// Allocates for windows up to `maximum`. Not while rendering.
    mutating func prepare(maximum: Int) {
        values = [Float](repeating: 0, count: maximum + 2)
        times = [Int](repeating: 0, count: maximum + 2)
        window = maximum
        reset()
    }

    mutating func reset() {
        head = 0
        count = 0
        time = 0
    }

    /// Empties the deque for a new window; the caller pushes the values
    /// the window already covers.
    mutating func restart(window: Int) {
        reset()
        self.window = min(window, values.count - 2)
    }

    @inline(__always)
    mutating func push(_ value: Float) -> Float {
        let size = values.count
        if count > 0 && times[head] < time - window {
            head = head + 1 == size ? 0 : head + 1
            count -= 1
        }
        while count > 0 {
            var last = head + count - 1
            if last >= size { last -= size }
            guard values[last] <= value else { break }
            count -= 1
        }
        var slot = head + count
        if slot >= size { slot -= size }
        values[slot] = value
        times[slot] = time
        count += 1
        time += 1
        return values[head]
    }
}

/// MODERN's UPWARD: the lifted sound is added to the original, and its
/// share `w` fades out smoothly as the music gets louder:
///
///     gain = 1 + (10^(UPWARD / 20) - 1) * w
///
/// Full below -16 dBFS, nothing at 0 dBFS, slightly negative above (less
/// drive into the limiter where it already works hard). The share drops within about
/// 1 ms, ahead of the peak (3 ms look-ahead). It comes back quickly after a
/// short peak (27 ms) and slowly after sustained loudness (290 ms): the slow
/// detector has then charged up. The audio is delayed by the look-ahead.
///
/// Render thread only after `prepare`.
final class MaximizerModernUpward {
    static let lookAheadSeconds = 0.003
    /// The slow detector sees a peak for this long, look-ahead included, so
    /// repeated short peaks add up in it and the share stays down.
    static let holdSeconds = 0.010
    static let attackSeconds = 0.001
    static let fastReleaseSeconds = 0.027
    /// Sustained loudness charges the slow detector fully in this time.
    static let chargeSeconds = 0.085
    static let slowReleaseSeconds = 0.290

    /// The share of the lifted sound by level, joined by a smooth curve.
    static let curveLevels: [Double] = [-16, -14, -12, -9, -6, -3, 0, 3, 6, 12]
    static let curveShares: [Double] = [1, 0.95, 0.82, 0.53, 0.28, 0.11, 0, -0.055, -0.085, -0.097]
    private static let lowestShare: Float = -0.097
    private static let stepsPerDecibel = 8
    private static let table: [Float] = makeTable()

    private(set) var lookAhead = 0
    /// Current gain (a little below 1 where the music is over 0 dBFS).
    private(set) var gain: Float = 1
    private var delayLeft: [Float] = [0]
    private var delayRight: [Float] = [0]
    private var index = 0
    private var peaks = MaximizerSlidingMaximum()
    private var heldPeaks = MaximizerSlidingMaximum()
    private var lastPeak: Float = -1
    private var lastHeldPeak: Float = -1
    /// 1 - share for the current peak (0 ... 1.097).
    private var dip: Float = 0
    /// The same for the peak held longer, which charges `slow`.
    private var heldDip: Float = 0
    private var slow: Float = 0
    private var fast: Float = 0
    /// 10^(UPWARD / 20) - 1, smoothed.
    private var lift: Float = 0
    private var liftSmoothing: Float = 1
    private var attack: Float = 1
    private var fastRelease: Float = 1
    private var charge: Float = 1
    private var slowRelease: Float = 1

    func prepare(sampleRate: Double, lookAhead: Int) {
        self.lookAhead = lookAhead
        delayLeft = [Float](repeating: 0, count: lookAhead + 1)
        delayRight = [Float](repeating: 0, count: lookAhead + 1)
        peaks.prepare(maximum: lookAhead)
        heldPeaks.prepare(maximum: max(lookAhead, Int((Self.holdSeconds * sampleRate).rounded())))
        func coefficient(_ seconds: Double) -> Float { Float(1 - exp(-1 / (seconds * sampleRate))) }
        attack = coefficient(Self.attackSeconds)
        fastRelease = coefficient(Self.fastReleaseSeconds)
        charge = Float(1 / (Self.chargeSeconds * sampleRate))
        slowRelease = coefficient(Self.slowReleaseSeconds)
        liftSmoothing = coefficient(0.02)
        _ = Self.table
        reset(amount: 0)
    }

    func reset(amount: Float) {
        for slot in delayLeft.indices {
            delayLeft[slot] = 0
            delayRight[slot] = 0
        }
        index = 0
        lift = Self.lift(amount)
        gain = 1
        resetDetector()
    }

    private func resetDetector() {
        peaks.reset()
        heldPeaks.reset()
        lastPeak = -1
        lastHeldPeak = -1
        dip = 0
        heldDip = 0
        slow = 0
        fast = 0
    }

    static func lift(_ decibels: Float) -> Float {
        decibels <= 0 ? 0 : pow(10, decibels / 20) - 1
    }

    @inline(__always)
    private static func dip(_ peak: Float) -> Float {
        1 - share(peak > 1e-9 ? 20 * log10(peak) : -180)
    }

    /// The share (1 ... -0.097) for a peak level in dBFS.
    @inline(__always)
    static func share(_ decibels: Float) -> Float {
        if decibels <= -16 { return 1 }
        if decibels >= 12 { return lowestShare }
        let position = (decibels + 16) * Float(stepsPerDecibel)
        let slot = Int(position)
        let fraction = position - Float(slot)
        return table[slot] + (table[slot + 1] - table[slot]) * fraction
    }

    /// Takes one frame in and gives back the one from `lookAhead` frames
    /// ago, lifted. `liftTarget` is `lift(UPWARD)`.
    @inline(__always)
    func process(_ left: inout Float, _ right: inout Float, liftTarget: Float) {
        let level = max(abs(left), abs(right))
        let readIndex = index == lookAhead ? 0 : index + 1
        delayLeft[index] = left
        delayRight[index] = right
        index = readIndex
        left = delayLeft[readIndex]
        right = delayRight[readIndex]

        if lift != liftTarget {
            if lift == 0 { resetDetector() }
            lift += (liftTarget - lift) * liftSmoothing
            if abs(liftTarget - lift) < 1e-5 { lift = liftTarget }
        }
        // Off: nothing to compute, and the samples pass unchanged.
        guard lift != 0 else {
            gain = 1
            return
        }

        let peak = peaks.push(level)
        if peak != lastPeak {
            lastPeak = peak
            dip = Self.dip(peak)
        }
        let heldPeak = heldPeaks.push(level)
        if heldPeak != lastHeldPeak {
            lastHeldPeak = heldPeak
            heldDip = heldPeak == peak ? dip : Self.dip(heldPeak)
        }
        let rest = max(dip - slow, 0)
        if heldDip > slow {
            slow = min(heldDip, slow + heldDip * charge)
        } else {
            slow += (heldDip - slow) * slowRelease
        }
        if rest > fast {
            fast += (rest - fast) * attack
        } else if rest > 0 {
            fast = rest
        } else {
            fast -= fast * fastRelease
        }
        gain = 1 + lift * (1 - min(1 - Self.lowestShare, slow + fast))
        left *= gain
        right *= gain
    }

    /// A monotone cubic through the curve points (Fritsch-Carlson).
    private static func makeTable() -> [Float] {
        let x = curveLevels, y = curveShares
        let count = x.count
        let slopes = (0..<count - 1).map { (y[$0 + 1] - y[$0]) / (x[$0 + 1] - x[$0]) }
        var tangents = [Double](repeating: 0, count: count)
        for i in 1..<count - 1 {
            // Harmonic mean: no overshoot between the points.
            tangents[i] = 2 * slopes[i - 1] * slopes[i] / (slopes[i - 1] + slopes[i])
        }
        tangents[count - 1] = slopes[count - 2]
        let steps = 28 * stepsPerDecibel
        return (0...steps + 1).map { step in
            let level = min(-16 + Double(step) / Double(stepsPerDecibel), 12)
            var i = 0
            while i < count - 2 && level > x[i + 1] { i += 1 }
            let width = x[i + 1] - x[i]
            let t = (level - x[i]) / width
            let t2 = t * t, t3 = t2 * t
            return Float(y[i] * (2 * t3 - 3 * t2 + 1) + width * tangents[i] * (t3 - 2 * t2 + t)
                + y[i + 1] * (3 * t2 - 2 * t3) + width * tangents[i + 1] * (t3 - t2))
        }
    }
}
