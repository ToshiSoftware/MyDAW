import Foundation

/// MODERN's limiter, stereo linked. Works on the reduction in dB:
///
///     needed       soft knee from THRESHOLD to the ceiling, per frame
///     bass hold    while a long (low) wave is over, its reduction is kept
///                  until the next half wave, so the gain does not move
///                  within the wave (which would distort it)
///     look-ahead   maximum over a window of W
///     slow tails   never less than the sum of two decaying parts
///                  (9.5 ms; about 0.1 s from CHARACTER 4 up)
///     smooth       two means of W/2: an S-shaped ramp that ends at the peak
///     output       the delayed frame, reduced
///
/// CHARACTER sets W and the tails: 0 is a plain clip, low values are loud
/// and fast, high values smooth. The delay is fixed, so the latency never
/// changes. The reduction is never less than the one the output frame
/// needs; the final clip only catches rounding (`safetyClips`).
///
/// Render thread only after `prepare`.
final class MaximizerModernLimiter {
    /// What one CHARACTER value stands for.
    struct Shape: Equatable {
        /// Look-ahead window in ms.
        var window: Float
        /// Share of the 9.5 ms tail at 12 dB of reduction.
        var middle: Float
        /// Share of the slow tail.
        var slow: Float
    }

    static let characters: [Float] = [0, 0.5, 1, 1.5, 2, 3, 4, 5, 6, 8, 10]
    static let shapes: [Shape] = [
        Shape(window: 0, middle: 0, slow: 0),
        Shape(window: 0.09, middle: 0.0035, slow: 0),
        Shape(window: 0.2, middle: 0.015, slow: 0),
        Shape(window: 0.4, middle: 0.04, slow: 0),
        Shape(window: 0.6, middle: 0.085, slow: 0),
        Shape(window: 1.15, middle: 0.14, slow: 0),
        Shape(window: 1.72, middle: 0.18, slow: 0.067),
        Shape(window: 2.4, middle: 0.18, slow: 0.175),
        Shape(window: 3.15, middle: 0.18, slow: 0.283),
        Shape(window: 4.9, middle: 0.12, slow: 0.646),
        Shape(window: 6.8, middle: 0.05, slow: 0.926)
    ]
    static let middleSeconds = 0.0095
    /// Bass hold: as long as the wave was over, less the first 0.5 ms.
    static let holdSkipSeconds = 0.0005
    static let longestHoldSeconds = 0.006

    static func shape(character: Float) -> Shape {
        guard character > 0 else { return shapes[0] }
        for i in 1..<characters.count where character <= characters[i] {
            let t = (character - characters[i - 1]) / (characters[i] - characters[i - 1])
            let a = shapes[i - 1], b = shapes[i]
            return Shape(window: a.window + (b.window - a.window) * t,
                         middle: a.middle + (b.middle - a.middle) * t,
                         slow: a.slow + (b.slow - a.slow) * t)
        }
        return shapes[shapes.count - 1]
    }

    private(set) var lookAhead = 0
    /// Current gain (<= 1).
    private(set) var gain: Float = 1
    private(set) var safetyClips = 0

    private var sampleRate = 48_000.0
    private var character: Float = -1
    private var shape = MaximizerModernLimiter.shapes[0]
    /// W in frames, and the two means' lengths (frames looked back).
    private var window = 0
    private var firstLength = 0
    private var secondLength = 0

    // Rings over the last lookAhead + 1 frames; `index` is the current one.
    private var size = 1
    private var index = 0
    private var delayLeft: [Float] = [0]
    private var delayRight: [Float] = [0]
    private var delayCeiling: [Float] = [1]
    /// The reduction each frame needs, without and with the bass hold.
    private var neededRing: [Float] = [0]
    private var heldRing: [Float] = [0]
    /// Inputs of the two means.
    private var firstRing: [Double] = [0]
    private var secondRing: [Double] = [0]
    private var firstSum = 0.0
    private var secondSum = 0.0
    private var peaks = MaximizerSlidingMaximum()

    private var middleTail: Float = 0
    private var slowTail: Float = 0
    private var middleDecay: Float = 0
    private var slowDecay: Float = 0

    // Bass hold.
    private var runSign: Float = 0
    private var runLength = 0
    private var runPeak: Float = 0
    private var heldReduction: Float = 0
    private var heldLength = 0
    private var holdFrames = 0
    private var holdSkip = 0
    private var longestHold = 0

    /// After W changes, the jump in the smoothed reduction fades out.
    private var offset: Float = 0
    private var offsetDecay: Float = 0
    private var lastSmoothed: Float = 0

    func prepare(sampleRate: Double, lookAhead: Int) {
        self.sampleRate = sampleRate
        self.lookAhead = lookAhead
        size = lookAhead + 1
        delayLeft = [Float](repeating: 0, count: size)
        delayRight = [Float](repeating: 0, count: size)
        delayCeiling = [Float](repeating: 1, count: size)
        neededRing = [Float](repeating: 0, count: size)
        heldRing = [Float](repeating: 0, count: size)
        firstRing = [Double](repeating: 0, count: size)
        secondRing = [Double](repeating: 0, count: size)
        peaks.prepare(maximum: lookAhead)
        middleDecay = Float(exp(-1 / (Self.middleSeconds * sampleRate)))
        offsetDecay = Float(exp(-1 / (0.003 * sampleRate)))
        holdSkip = Int((Self.holdSkipSeconds * sampleRate).rounded())
        longestHold = Int((Self.longestHoldSeconds * sampleRate).rounded())
        character = -1
        reset()
    }

    func reset() {
        for slot in 0..<size {
            delayLeft[slot] = 0
            delayRight[slot] = 0
            delayCeiling[slot] = 1
            neededRing[slot] = 0
            heldRing[slot] = 0
            firstRing[slot] = 0
            secondRing[slot] = 0
        }
        index = 0
        firstSum = 0
        secondSum = 0
        peaks.restart(window: window)
        middleTail = 0
        slowTail = 0
        runSign = 0
        runLength = 0
        runPeak = 0
        heldReduction = 0
        heldLength = 0
        holdFrames = 0
        offset = 0
        lastSmoothed = 0
        gain = 1
    }

    /// CHARACTER (cheap when unchanged).
    func setCharacter(_ value: Float) {
        guard value != character else { return }
        character = value
        shape = Self.shape(character: value)
        let slowSeconds = 0.105 + 0.025 * Double(min(max((value - 4) / 6, 0), 1))
        slowDecay = Float(exp(-1 / (slowSeconds * sampleRate)))
        let frames = min(Int((Double(shape.window) / 1_000 * sampleRate).rounded()), lookAhead)
        guard frames != window else { return }
        window = frames
        firstLength = frames / 2
        secondLength = frames - firstLength
        // The look-ahead window again: the frames now lookAhead ... lookAhead - W back.
        peaks.restart(window: window)
        if window > 0 {
            for back in stride(from: window, through: 1, by: -1) {
                _ = peaks.push(heldRing[slot(back + lookAhead - window)])
            }
        }
        rebuildSums(includingCurrent: false)
        offset += lastSmoothed - smoothed
    }

    private var smoothed: Float {
        let value = Float(secondSum / Double(secondLength + 1))
        return value > 1e-6 ? value : 0
    }

    /// Ring slot `back` frames before the current one (0...lookAhead).
    @inline(__always)
    private func slot(_ back: Int) -> Int {
        let slot = index - back
        return slot < 0 ? slot + size : slot
    }

    /// The means' sums from the rings, up to the current frame or the last.
    private func rebuildSums(includingCurrent: Bool) {
        let newest = includingCurrent ? 0 : 1
        firstSum = 0
        secondSum = 0
        for back in 0...firstLength { firstSum += firstRing[slot(min(back + newest, lookAhead))] }
        for back in 0...secondLength { secondSum += secondRing[slot(min(back + newest, lookAhead))] }
    }

    /// Takes one frame in and gives back the one from `lookAhead` frames
    /// ago, limited to the ceiling it came in with (linear values).
    @inline(__always)
    func process(_ left: inout Float, _ right: inout Float, ceiling: Float, threshold: Float) {
        let sample = abs(left) >= abs(right) ? left : right
        let peak = abs(sample)
        // A hair under the ceiling, so rounding cannot push a peak over it.
        let limit = ceiling * MaximizerLimiter.margin
        var needed: Float = 0
        if peak > limit || (peak > threshold && threshold < limit) {
            let x = 20 * log10(peak)
            needed = max(0, x - 20 * log10(limit))
            if threshold < limit {
                needed = max(needed, x - MaximizerLimiter.curve(x, threshold: 20 * log10(threshold),
                                                                ceiling: 20 * log10(ceiling)))
            }
        }
        delayLeft[index] = left
        delayRight[index] = right
        delayCeiling[index] = ceiling
        neededRing[index] = needed
        heldRing[index] = character > 0 ? bassHold(needed, sample: sample) : needed

        // Look-ahead: the maximum over the W + 1 frames from the output frame on.
        let ahead = peaks.push(heldRing[slot(lookAhead - window)])

        // Tails: the two parts add up, and only count above what is needed.
        middleTail = max(middleTail * middleDecay,
                         min(shape.middle * ahead / 12, 1 - shape.slow) * ahead)
        slowTail = max(slowTail * slowDecay, shape.slow * ahead)
        if middleTail < 1e-4 { middleTail = 0 }
        if slowTail < 1e-4 { slowTail = 0 }
        let wanted = Double(max(ahead, middleTail + slowTail))

        // Two means. The frames leaving are read before the new ones are
        // written: at the full length they share a slot.
        firstSum -= firstRing[firstLength == lookAhead ? index : slot(firstLength + 1)]
        firstRing[index] = wanted
        firstSum += wanted
        let half = firstSum / Double(firstLength + 1)
        secondSum -= secondRing[secondLength == lookAhead ? index : slot(secondLength + 1)]
        secondRing[index] = half
        secondSum += half
        // Clear the running sums' rounding drift once per ring.
        if index == 0 { rebuildSums(includingCurrent: true) }

        let readIndex = index == lookAhead ? 0 : index + 1
        lastSmoothed = smoothed
        var reduction = lastSmoothed
        if offset != 0 {
            offset = abs(offset) < 1e-4 ? 0 : offset * offsetDecay
            reduction = max(0, reduction + offset)
        }
        reduction = max(reduction, neededRing[readIndex])
        gain = reduction == 0 ? 1 : exp(reduction * Float(-M_LN10 / 20))

        index = readIndex
        let clip = delayCeiling[readIndex]
        left = delayLeft[readIndex] * gain
        right = delayRight[readIndex] * gain
        if abs(left) > clip {
            left = left > 0 ? clip : -clip
            safetyClips += 1
        }
        if abs(right) > clip {
            right = right > 0 ? clip : -clip
            safetyClips += 1
        }
    }

    /// Keeps a half wave's largest reduction until the next one takes over,
    /// for about as long as the half wave was over. Short (high) waves are
    /// not held, so they release at full speed.
    @inline(__always)
    private func bassHold(_ needed: Float, sample: Float) -> Float {
        guard needed > 0 || holdFrames > 0 else {
            runLength = 0
            heldReduction = 0
            return 0
        }
        if needed > 0 {
            let sign: Float = sample > 0 ? 1 : -1
            if sign != runSign || runLength == 0 {
                runSign = sign
                runLength = 0
                runPeak = 0
            }
            runLength += 1
            runPeak = max(runPeak, needed)
            if needed >= heldReduction || holdFrames == 0 {
                heldReduction = runPeak
                heldLength = runLength
                holdFrames = 1
            }
            // Nearly as high as the one being held: it carries the hold on.
            if runPeak >= heldReduction * 0.7 {
                heldLength = max(heldLength, runLength)
                holdFrames = max(holdFrames, 1 + min(max(heldLength - holdSkip, 0), longestHold))
            }
        } else {
            runLength = 0
        }
        holdFrames -= 1
        // Fades in over CHARACTER 0...1: 0 is a plain clip.
        return needed + (max(needed, heldReduction) - needed) * min(character, 1)
    }
}
