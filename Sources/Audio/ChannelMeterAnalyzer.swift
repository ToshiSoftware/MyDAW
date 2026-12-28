import Accelerate
import Foundation

/// The meter types of the channel meter's IN and OUT.
enum ChannelMeterType: Int, CaseIterable {
    case peak, vu, rms, loudness

    var title: String {
        switch self {
        case .peak: return "PEAK"
        case .vu: return "VU"
        case .rms: return "RMS"
        case .loudness: return "LOUD"
        }
    }
}

/// Every meter type measured at once, so switching the type shows the right
/// level at once. Levels are in dB; loudness is one value for both sides.
struct ChannelLevels {
    static let floor = -120.0

    var peak = (left: floor, right: floor)
    var peakHold = (left: floor, right: floor)
    var peakMax = floor
    /// In VU: 0 VU is a sine at -18 dBFS.
    var vu = (left: floor, right: floor)
    var vuMax = floor
    var rms = (left: floor, right: floor)
    var rmsMax = floor
    var momentary = floor
    var shortTerm = floor
    var integrated = floor
    var momentaryMax = floor
}

/// Peak, VU, RMS and loudness of one stereo point.
final class ChannelLevelDetector {
    /// 0 VU.
    static let vuReference = -18.0
    /// dB per second the peak bar falls.
    static let peakFall = 20.0
    static let peakHoldTime = 1.5

    private let sampleRate: Double
    private(set) var levels = ChannelLevels()

    // VU: the needle as a damped spring driven by the rectified signal:
    // 99 % after 300 ms with about 1 % overshoot.
    private static let vuDamping = 0.81
    private static let vuFrequency = 13.4
    private var vuPosition = (0.0, 0.0)
    private var vuVelocity = (0.0, 0.0)

    // RMS and loudness: means over 10 ms blocks.
    private let blockFrames: Int
    private var blockCount = 0
    private var blockSquares = (0.0, 0.0)
    private var blockWeighted = 0.0
    private var squaresLeft = BlockHistory(count: 30)
    private var squaresRight = BlockHistory(count: 30)
    private var momentaryBlocks = BlockHistory(count: 40)
    private var shortTermBlocks = BlockHistory(count: 300)
    private var shelves: [KWeightingBiquad]
    private var passes: [KWeightingBiquad]

    // Integrated: 400 ms blocks every 100 ms, counted per 0.1 LU.
    private static let histogramFloor = -70.0
    private var histogram = [Int](repeating: 0, count: 900)
    private var blocksSinceGate = 0
    private var blocksSeen = 0

    private var holdAge = (0.0, 0.0)

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
        blockFrames = max(1, Int((sampleRate / 100).rounded()))
        shelves = (0..<2).map { _ in KWeightingBiquad.shelf(sampleRate: sampleRate) }
        passes = (0..<2).map { _ in KWeightingBiquad.highPass(sampleRate: sampleRate) }
    }

    /// Forgets the maxima and the integrated loudness.
    func resetMaxima() {
        levels.peakMax = ChannelLevels.floor
        levels.vuMax = ChannelLevels.floor
        levels.rmsMax = ChannelLevels.floor
        levels.momentaryMax = ChannelLevels.floor
        levels.integrated = ChannelLevels.floor
        levels.peakHold = levels.peak
        histogram = [Int](repeating: 0, count: histogram.count)
        blocksSinceGate = 0
        blocksSeen = 0
    }

    func process(left: [Float], right: [Float]) {
        let frames = min(left.count, right.count)
        guard frames > 0 else { return }
        let dt = 1.0 / sampleRate
        let spring = Self.vuFrequency * Self.vuFrequency
        let friction = 2 * Self.vuDamping * Self.vuFrequency
        var peak = (Float(0), Float(0))
        for frame in 0..<frames {
            let l = left[frame].isFinite ? left[frame] : 0
            let r = right[frame].isFinite ? right[frame] : 0
            peak.0 = max(peak.0, abs(l))
            peak.1 = max(peak.1, abs(r))
            vuVelocity.0 += (spring * (Double(abs(l)) - vuPosition.0) - friction * vuVelocity.0) * dt
            vuVelocity.1 += (spring * (Double(abs(r)) - vuPosition.1) - friction * vuVelocity.1) * dt
            vuPosition.0 += vuVelocity.0 * dt
            vuPosition.1 += vuVelocity.1 * dt

            let x = Double(l), y = Double(r)
            blockSquares.0 += x * x
            blockSquares.1 += y * y
            let weightedLeft = passes[0].process(shelves[0].process(x))
            let weightedRight = passes[1].process(shelves[1].process(y))
            blockWeighted += weightedLeft * weightedLeft + weightedRight * weightedRight
            blockCount += 1
            if blockCount == blockFrames { finishBlock() }
        }
        finish(peak: peak, seconds: Double(frames) * dt)
    }

    private func finishBlock() {
        let scale = 1.0 / Double(blockFrames)
        squaresLeft.append(blockSquares.0 * scale)
        squaresRight.append(blockSquares.1 * scale)
        momentaryBlocks.append(blockWeighted * scale)
        shortTermBlocks.append(blockWeighted * scale)
        blockCount = 0
        blockSquares = (0, 0)
        blockWeighted = 0

        levels.rms = (Self.decibels(power: squaresLeft.mean), Self.decibels(power: squaresRight.mean))
        levels.rmsMax = max(levels.rmsMax, levels.rms.left, levels.rms.right)
        levels.momentary = Self.loudness(momentaryBlocks.mean)
        levels.momentaryMax = max(levels.momentaryMax, levels.momentary)
        levels.shortTerm = Self.loudness(shortTermBlocks.mean)

        blocksSeen += 1
        blocksSinceGate += 1
        // The first gating block needs its whole 400 ms.
        if blocksSinceGate >= 10, blocksSeen >= 40 {
            blocksSinceGate = 0
            if levels.momentary > Self.histogramFloor {
                let bin = Int((levels.momentary - Self.histogramFloor) * 10)
                histogram[min(histogram.count - 1, max(0, bin))] += 1
                levels.integrated = integratedLoudness()
            }
        }
    }

    /// BS.1770 gating over the histogram: -70 LUFS absolute (its floor) and
    /// 10 LU below the mean of what is left.
    private func integratedLoudness() -> Double {
        func mean(from first: Int) -> Double {
            var power = 0.0, count = 0
            for bin in max(0, first)..<histogram.count where histogram[bin] > 0 {
                power += Double(histogram[bin]) * pow(10, (Self.histogramFloor + (Double(bin) + 0.5) / 10 + 0.691) / 10)
                count += histogram[bin]
            }
            return count > 0 ? Self.loudness(power / Double(count)) : ChannelLevels.floor
        }
        let gate = mean(from: 0) - 10
        return mean(from: Int(((gate - Self.histogramFloor) * 10).rounded(.up)))
    }

    private func finish(peak: (Float, Float), seconds: Double) {
        let now = (Self.decibels(Double(peak.0)), Self.decibels(Double(peak.1)))
        let fall = Self.peakFall * seconds
        levels.peak.left = max(now.0, levels.peak.left - fall, ChannelLevels.floor)
        levels.peak.right = max(now.1, levels.peak.right - fall, ChannelLevels.floor)
        levels.peakMax = max(levels.peakMax, now.0, now.1)
        hold(&levels.peakHold.left, &holdAge.0, now.0, bar: levels.peak.left, seconds: seconds)
        hold(&levels.peakHold.right, &holdAge.1, now.1, bar: levels.peak.right, seconds: seconds)

        // Mean of a rectified sine is 2/π of its peak.
        let scale = Double.pi / 2
        levels.vu = (Self.decibels(max(0, vuPosition.0) * scale) - Self.vuReference,
                     Self.decibels(max(0, vuPosition.1) * scale) - Self.vuReference)
        levels.vuMax = max(levels.vuMax, levels.vu.left, levels.vu.right)
    }

    private func hold(_ held: inout Double, _ age: inout Double, _ now: Double, bar: Double, seconds: Double) {
        age += seconds
        if now >= held {
            held = now
            age = 0
        } else if age > Self.peakHoldTime {
            held = bar
        }
    }

    static func decibels(_ amplitude: Double) -> Double {
        amplitude > 1e-6 ? 20 * log10(amplitude) : ChannelLevels.floor
    }

    static func decibels(power: Double) -> Double {
        power > 1e-12 ? 10 * log10(power) : ChannelLevels.floor
    }

    private static func loudness(_ power: Double) -> Double {
        power > 1e-12 ? 10 * log10(power) - 0.691 : ChannelLevels.floor
    }

    /// The mean of the last `count` values, zeros before the first.
    private struct BlockHistory {
        private var values: [Double]
        private var index = 0

        init(count: Int) { values = [Double](repeating: 0, count: count) }

        mutating func append(_ value: Double) {
            values[index] = value
            index = (index + 1) % values.count
        }

        var mean: Double { vDSP.mean(values) }
    }
}

/// The spectrum of one stereo point, as levels at `pointCount` frequencies
/// spaced evenly on a logarithmic axis.
///
/// Each point is the power in a band 1/24 octave wide (never narrower than
/// three bins), so a sine reads its own peak level anywhere on the axis. Lows
/// come from a long FFT (3 Hz steps) and highs from a short one, which
/// follows drums and consonants; they cross over between 1.2 and 2.4 kHz.
final class ChannelSpectrum {
    static let lowestFrequency = 20.0
    static let highestFrequency = 20_000.0
    /// dB per second the curve falls.
    static let fall = 36.0
    /// Seconds the peak curve stays, and dB per second it falls after that.
    /// The fall sets in over a second, so points that let go one after the
    /// other do not tear the curve.
    static let holdTime = 3.0
    static let holdFall = 10.0

    let pointCount: Int
    private(set) var levels: [Double]
    private(set) var holds: [Double]
    /// The peak curve stays until it is reset.
    var holdsForever = false

    private var holdAges: [Double]
    private let long: Transform
    private let short: Transform
    private let shortShare: [Double]

    static func frequency(at fraction: Double) -> Double {
        lowestFrequency * pow(highestFrequency / lowestFrequency, fraction)
    }

    init(sampleRate: Double, pointCount: Int) {
        self.pointCount = pointCount
        levels = [Double](repeating: ChannelLevels.floor, count: pointCount)
        holds = levels
        holdAges = [Double](repeating: 0, count: pointCount)
        let frequencies = (0..<pointCount).map { Self.frequency(at: Double($0) / Double(max(1, pointCount - 1))) }
        // The same time and bin width at every sample rate.
        let extra = max(0, Int(log2(sampleRate / 48_000).rounded()))
        long = Transform(log2Size: 14 + extra, sampleRate: sampleRate, frequencies: frequencies)
        short = Transform(log2Size: 12 + extra, sampleRate: sampleRate, frequencies: frequencies)
        shortShare = frequencies.map { min(1, max(0, log2($0 / 1_200))) }
    }

    func reset() {
        levels = [Double](repeating: ChannelLevels.floor, count: pointCount)
        holds = levels
        long.clear()
        short.clear()
    }

    func resetHolds() { holds = levels }

    func process(left: [Float], right: [Float], seconds: Double) {
        long.append(left, right)
        short.append(left, right)
        let low = long.bandPowers()
        let high = short.bandPowers()
        for point in 0..<pointCount {
            let share = shortShare[point]
            let now = ChannelLevelDetector.decibels(power: low[point] * (1 - share) + high[point] * share)
            levels[point] = max(now, levels[point] - Self.fall * seconds, ChannelLevels.floor)
            holdAges[point] += seconds
            if levels[point] >= holds[point] {
                holds[point] = levels[point]
                holdAges[point] = 0
            } else if !holdsForever, holdAges[point] > Self.holdTime {
                let speed = Self.holdFall * min(1, holdAges[point] - Self.holdTime)
                holds[point] = max(levels[point], holds[point] - speed * seconds)
            }
        }
    }

    /// One FFT size: the latest frames, windowed, and the weights that
    /// gather its bins into the bands.
    private final class Transform {
        private struct Band {
            var first: Int
            var weights: [Double]
        }

        private let size: Int
        private let fft: vDSP.FFT<DSPSplitComplex>
        private let window: [Float]
        private let scale: Double
        private var bands: [Band] = []
        private var left: [Float]
        private var right: [Float]
        private var windowed: [Float]
        private var real: [Float]
        private var imaginary: [Float]
        private var outReal: [Float]
        private var outImaginary: [Float]
        private var power: [Double]

        init(log2Size: Int, sampleRate: Double, frequencies: [Double]) {
            size = 1 << log2Size
            fft = vDSP.FFT(log2n: vDSP_Length(log2Size), radix: .radix2, ofType: DSPSplitComplex.self)!
            window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: size, isHalfWindow: false)
            let windowPower = window.reduce(0.0) { $0 + Double($1) * Double($1) }
            // vDSP's real FFT returns twice the transform. Summed over its
            // bins, a sine of peak A then gives A².
            scale = 4.0 / (4.0 * Double(size) * windowPower)
            left = [Float](repeating: 0, count: size)
            right = left
            windowed = left
            let half = size / 2
            real = [Float](repeating: 0, count: half)
            imaginary = real
            outReal = real
            outImaginary = real
            power = [Double](repeating: 0, count: half)
            let binWidth = sampleRate / Double(size)
            bands = frequencies.map { frequency in
                // A raised cosine: `width` wide at half its height.
                let width = max(frequency * (pow(2, 1.0 / 24) - 1), 3 * binWidth)
                let first = max(1, Int(((frequency - width) / binWidth).rounded(.up)))
                let last = min(half - 1, Int((frequency + width) / binWidth))
                guard frequency < sampleRate / 2, first <= last else { return Band(first: 1, weights: []) }
                let weights = (first...last).map {
                    0.5 + 0.5 * cos(.pi * (Double($0) * binWidth - frequency) / width)
                }
                // What a sine at this frequency loses to the band's slopes
                // is given back, so it reads its own level.
                let seen = zip(first...last, weights).reduce(0.0) { sum, item in
                    sum + item.1 * Self.hannPower(at: Double(item.0) - frequency / binWidth)
                }
                return Band(first: first, weights: weights.map { $0 / max(0.5, seen) })
            }
        }

        /// The share of a sine's power in a bin `offset` bins away from it.
        private static func hannPower(at offset: Double) -> Double {
            if abs(offset) < 1e-6 { return 1 / 1.5 }
            if abs(abs(offset) - 1) < 1e-6 { return 0.25 / 1.5 }
            let lobe = sin(.pi * offset) / (.pi * offset * (1 - offset * offset))
            return lobe * lobe / 1.5
        }

        func clear() {
            left = [Float](repeating: 0, count: size)
            right = left
        }

        func append(_ newLeft: [Float], _ newRight: [Float]) {
            Self.append(newLeft, to: &left, size: size)
            Self.append(newRight, to: &right, size: size)
        }

        private static func append(_ new: [Float], to buffer: inout [Float], size: Int) {
            if new.count >= size {
                buffer = Array(new.suffix(size))
            } else if !new.isEmpty {
                buffer.removeFirst(new.count)
                buffer.append(contentsOf: new)
            }
        }

        /// Mean power of the two sides: a mono sound reads its own level,
        /// and sides in opposite phase do not cancel.
        func bandPowers() -> [Double] {
            vDSP.fill(&power, with: 0)
            addPower(of: left)
            addPower(of: right)
            return bands.map { band in
                var sum = 0.0
                for (offset, weight) in band.weights.enumerated() {
                    sum += weight * power[band.first + offset]
                }
                return sum * scale / 2
            }
        }

        private func addPower(of signal: [Float]) {
            vDSP.multiply(signal, window, result: &windowed)
            let half = size / 2
            real.withUnsafeMutableBufferPointer { realPointer in
                imaginary.withUnsafeMutableBufferPointer { imaginaryPointer in
                    outReal.withUnsafeMutableBufferPointer { outRealPointer in
                        outImaginary.withUnsafeMutableBufferPointer { outImaginaryPointer in
                            var input = DSPSplitComplex(realp: realPointer.baseAddress!, imagp: imaginaryPointer.baseAddress!)
                            var output = DSPSplitComplex(realp: outRealPointer.baseAddress!, imagp: outImaginaryPointer.baseAddress!)
                            windowed.withUnsafeBytes { bytes in
                                vDSP_ctoz(bytes.bindMemory(to: DSPComplex.self).baseAddress!, 2, &input, 1, vDSP_Length(half))
                            }
                            fft.forward(input: input, output: &output)
                        }
                    }
                }
            }
            for bin in 1..<half {
                let re = Double(outReal[bin]), im = Double(outImaginary[bin])
                let value = re * re + im * im
                if value.isFinite { power[bin] += value }
            }
        }
    }
}

/// Which signal the graph shows.
enum ChannelMeterGraphSource: Int {
    /// What the channel sends on.
    case output
    /// What comes into the channel, before its fader and plug-ins.
    case input
}

struct ChannelMeterReading {
    var input = ChannelLevels()
    var output = ChannelLevels()
    var spectrum: [Double] = []
    var holds: [Double] = []
}

/// Measures the two captured points off the main thread. Every call goes
/// through its queue.
final class ChannelMeterAnalyzer: @unchecked Sendable {
    static let pointCount = 560
    private static let idleTime = 0.1

    private let queue = DispatchQueue(label: "MyDAW.ChannelMeter", qos: .userInitiated)
    private let inputCapture: ChannelMeterCapture
    private let outputCapture: ChannelMeterCapture
    private var sampleRate = 0.0
    private var inputDetector: ChannelLevelDetector?
    private var outputDetector: ChannelLevelDetector?
    private var spectrum: ChannelSpectrum?
    private var source = ChannelMeterGraphSource.output
    private var holdsForever = false
    private var inputPosition: Int64 = 0
    private var outputPosition: Int64 = 0
    private var lastUpdate = 0.0
    private var lastAudio = 0.0
    private var left: [Float] = []
    private var right: [Float] = []
    private var outLeft: [Float] = []
    private var outRight: [Float] = []

    init(input: ChannelMeterCapture = .input, output: ChannelMeterCapture = .output) {
        inputCapture = input
        outputCapture = output
    }

    /// A new channel: everything measured so far belongs to another one.
    func restart(sampleRate: Double) {
        queue.async { self.start(sampleRate) }
    }

    private func start(_ rate: Double) {
        sampleRate = rate > 0 ? rate : 48_000
        inputDetector = ChannelLevelDetector(sampleRate: sampleRate)
        outputDetector = ChannelLevelDetector(sampleRate: sampleRate)
        let spectrum = ChannelSpectrum(sampleRate: sampleRate, pointCount: Self.pointCount)
        spectrum.holdsForever = holdsForever
        self.spectrum = spectrum
        inputPosition = inputCapture.writtenFrames
        outputPosition = outputCapture.writtenFrames
        lastUpdate = 0
        lastAudio = 0
    }

    func setSource(_ source: ChannelMeterGraphSource) {
        queue.async {
            guard self.source != source else { return }
            self.source = source
            self.spectrum?.reset()
        }
    }

    func setHoldsForever(_ holds: Bool) {
        queue.async {
            self.holdsForever = holds
            self.spectrum?.holdsForever = holds
        }
    }

    func resetInput() { queue.async { self.inputDetector?.resetMaxima() } }
    func resetOutput() { queue.async { self.outputDetector?.resetMaxima() } }
    func resetHolds() { queue.async { self.spectrum?.resetHolds() } }

    /// Measures what arrived since the last call, then `completion` on the
    /// main thread.
    func update(at time: Double, completion: @escaping @MainActor (ChannelMeterReading) -> Void) {
        queue.async {
            guard let reading = self.measure(at: time) else { return }
            DispatchQueue.main.async { completion(reading) }
        }
    }

    func measureNow(at time: Double) -> ChannelMeterReading? {
        queue.sync { measure(at: time) }
    }

    private func measure(at time: Double) -> ChannelMeterReading? {
        guard let inputDetector, let outputDetector, let spectrum else { return nil }
        let elapsed = lastUpdate > 0 ? min(0.5, max(0, time - lastUpdate)) : 0
        lastUpdate = time
        inputCapture.read(from: &inputPosition, left: &left, right: &right)
        outputCapture.read(from: &outputPosition, left: &outLeft, right: &outRight)
        if !left.isEmpty || !outLeft.isEmpty {
            lastAudio = time
        } else if time - lastAudio > Self.idleTime {
            // The engine is stopped: the meters fall instead of standing.
            left = [Float](repeating: 0, count: Int(elapsed * sampleRate))
            right = left
            outLeft = left
            outRight = left
        }
        inputDetector.process(left: left, right: right)
        outputDetector.process(left: outLeft, right: outRight)
        if source == .input {
            spectrum.process(left: left, right: right, seconds: elapsed)
        } else {
            spectrum.process(left: outLeft, right: outRight, seconds: elapsed)
        }
        return ChannelMeterReading(input: inputDetector.levels, output: outputDetector.levels,
                                   spectrum: spectrum.levels, holds: spectrum.holds)
    }
}
