import AudioToolbox
import Foundation
#if canImport(MyPlugInCore)
import MyPlugInCore
#endif

/// What the graph and the GR meter show.
public struct ExpanderReadings: Equatable, Sendable {
    /// Highest detected level since the editor last asked, linear.
    public var level: Float = 0
    /// The gain now, in dB (<= 0).
    public var reduction: Float = 0

    public init(level: Float = 0, reduction: Float = 0) {
        self.level = level
        self.reduction = reduction
    }
}

/// Highest value of the last `window` samples (monotonic deque, O(1)).
struct ExpanderPeakWindow {
    private var values: [Float] = [0]
    private var times: [Int] = [0]
    private var window = 1
    private var head = 0
    private var count = 0
    private var time = 0

    mutating func prepare(window: Int) {
        self.window = max(1, window)
        values = [Float](repeating: 0, count: self.window)
        times = [Int](repeating: 0, count: self.window)
        reset()
    }

    mutating func reset() {
        head = 0
        count = 0
        time = 0
    }

    @inline(__always)
    mutating func push(_ value: Float) -> Float {
        if count > 0 && times[head] <= time - window {
            head = head + 1 == window ? 0 : head + 1
            count -= 1
        }
        while count > 0 {
            var last = head + count - 1
            if last >= window { last -= window }
            guard values[last] <= value else { break }
            count -= 1
        }
        var slot = head + count
        if slot >= window { slot -= window }
        values[slot] = value
        times[slot] = time
        count += 1
        time += 1
        return values[head]
    }
}

/// The whole MyExpander signal path, independent of Audio Unit APIs:
///
///     input ─┬───────────────────────────────────── delay D ─ × gain ─ output
///            └─ louder channel ─ (delay D) ─ peak of 10 ms ─ curve ─ ATTACK / HOLD / RELEASE
///
/// The audio always lags by D = 2 ms, reported as latency, so neither LOOK
/// AHEAD nor bypass shifts the sound. With LOOK AHEAD the detector hears
/// the input undelayed and the gain starts opening D before a note comes
/// out; without it the detector is delayed too. The 10 ms peak keeps the
/// gain still between the crests of low notes (down to 50 Hz).
///
/// Both channels get one gain, from the louder. Fully open, the output is
/// the delayed input bit for bit.
///
/// Threading: `prepare` and `reset` while not rendering, `process` on the
/// render thread; targets, flags and readings are single aligned words
/// written from either side.
public final class ExpanderKernel: MyFXKernel {
    static let lookAheadSeconds = 0.002
    static let detectorSeconds = 0.01
    private static let glideSeconds = 0.02
    private static let fadeSeconds = 0.01
    /// Below any setting; what silence reads as.
    private static let silence = -200.0

    public private(set) var sampleRate = 48_000.0

    private let targets = UnsafeMutablePointer<Float>.allocate(capacity: ExpanderParameter.addressCount)
    private let resetRequests = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
    private let bypassFlag = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
    /// Detected peak (linear), gain now (dB).
    private let readings = UnsafeMutablePointer<Float>.allocate(capacity: 2)
    private let meterPeaks = MyFXMeterPeaks()
    private var handledResets: Int32 = 0
    private var isPrepared = false

    // Render-thread state.
    private var peakWindow = ExpanderPeakWindow()
    /// Rings of D frames: the audio and the detector's level.
    private var delayLeft: [Float] = [0]
    private var delayRight: [Float] = [0]
    private var delayLevel: [Float] = [0]
    private var ringIndex = 0
    private var threshold = MyFXGlide()
    private var ratio = MyFXGlide()
    private var range = MyFXGlide()
    /// The gain in dB and as a factor.
    private var gain = 0.0
    private var factor: Float = 1
    private var holdLeft = 0
    private var bypass = MyFXFade()
    private var smoothing = 0.0
    private var fadeStep: Float = 0

    public init() {
        targets.initialize(repeating: 0, count: ExpanderParameter.addressCount)
        for parameter in ExpanderParameter.allCases {
            targets[parameter.rawValue] = parameter.defaultValue
        }
        resetRequests.initialize(to: 0)
        bypassFlag.initialize(to: 0)
        readings.initialize(repeating: 0, count: 2)
    }

    deinit {
        targets.deallocate()
        resetRequests.deallocate()
        bypassFlag.deallocate()
        readings.deallocate()
    }

    // MARK: Control (any thread)

    public func setTarget(_ parameter: ExpanderParameter, _ value: Float) {
        targets[parameter.rawValue] = parameter.clamped(value)
    }

    public func target(_ parameter: ExpanderParameter) -> Float {
        targets[parameter.rawValue]
    }

    public func applyParameter(_ address: AUParameterAddress, _ value: AUValue) {
        guard let parameter = ExpanderParameter(rawValue: Int(address)) else { return }
        setTarget(parameter, value)
    }

    public func targetValue(_ address: AUParameterAddress) -> AUValue {
        ExpanderParameter(rawValue: Int(address)).map(target) ?? 0
    }

    public func requestReset() {
        resetRequests.pointee &+= 1
    }

    public var isBypassed: Bool {
        get { bypassFlag.pointee != 0 }
        set { bypassFlag.pointee = newValue ? 1 : 0 }
    }

    public var tailTime: Double { 0 }

    public var latencySamples: Int { Self.lookAhead(sampleRate: sampleRate) }

    static func lookAhead(sampleRate: Double) -> Int {
        max(1, Int((lookAheadSeconds * sampleRate).rounded()))
    }

    public func takeMeterPeaks() -> MyFXPeaks {
        meterPeaks.take()
    }

    /// The detected peak since the last call, and the gain now.
    public func takeReadings() -> ExpanderReadings {
        let taken = ExpanderReadings(level: readings[0], reduction: readings[1])
        readings[0] = 0
        return taken
    }

    // MARK: Setup (not while rendering)

    public func prepare(sampleRate: Double, maximumFrames: Int) {
        self.sampleRate = sampleRate
        delayLeft = [Float](repeating: 0, count: latencySamples)
        delayRight = delayLeft
        delayLevel = delayLeft
        peakWindow.prepare(window: Int((Self.detectorSeconds * sampleRate).rounded()))
        smoothing = MyFXGlide.coefficient(seconds: Self.glideSeconds, sampleRate: sampleRate)
        fadeStep = Float(1 / (Self.fadeSeconds * sampleRate))
        isPrepared = true
        reset()
    }

    /// Clears the audio state and jumps every smoothed value to its target;
    /// the gate starts closed.
    public func reset() {
        for index in delayLeft.indices {
            delayLeft[index] = 0
            delayRight[index] = 0
            delayLevel[index] = 0
        }
        ringIndex = 0
        peakWindow.reset()
        threshold.jump(to: Double(target(.threshold)))
        ratio.jump(to: Double(target(.ratio)))
        range.jump(to: Double(target(.range)))
        gain = ExpanderCurve(threshold: threshold.value, ratio: ratio.value, range: range.value)
            .gain(at: Self.silence)
        factor = Self.factor(gain)
        holdLeft = 0
        bypass.jump(to: isBypassed)
        handledResets = resetRequests.pointee
    }

    // MARK: Render

    public func process(
        inputLeft: UnsafePointer<Float>,
        inputRight: UnsafePointer<Float>,
        outputLeft: UnsafeMutablePointer<Float>,
        outputRight: UnsafeMutablePointer<Float>?,
        frameCount: Int
    ) {
        guard isPrepared, frameCount > 0 else { return }
        if resetRequests.pointee != handledResets {
            reset()
        }
        // Before processing: output may be the same memory as input.
        meterPeaks.recordInput(inputLeft, inputRight, frameCount)

        let thresholdTarget = Double(target(.threshold))
        let ratioTarget = Double(target(.ratio))
        let rangeTarget = Double(target(.range))
        let attack = MyFXGlide.coefficient(seconds: Double(target(.attack)) / 1_000, sampleRate: sampleRate)
        let release = MyFXGlide.coefficient(seconds: Double(target(.release)) / 1_000, sampleRate: sampleRate)
        let holdFrames = Int(Double(target(.hold)) / 1_000 * sampleRate)
        let looksAhead = target(.lookAhead) >= 0.5
        let bypassed = isBypassed
        let delay = delayLeft.count

        var curve = ExpanderCurve(threshold: threshold.value, ratio: ratio.value, range: range.value)
        var gain = self.gain
        var factor = self.factor
        var holdLeft = self.holdLeft
        var ringIndex = self.ringIndex
        var highest = readings[0]
        // The curve is worked out again only when the peak or a setting moves.
        var lastPeak: Float = -1
        var wanted = 0.0

        for frame in 0..<frameCount {
            let inLeft = inputLeft[frame]
            let inRight = inputRight[frame]
            let level = max(abs(inLeft), abs(inRight))
            let delayedLeft = delayLeft[ringIndex]
            let delayedRight = delayRight[ringIndex]
            let delayedLevel = delayLevel[ringIndex]
            delayLeft[ringIndex] = inLeft
            delayRight[ringIndex] = inRight
            delayLevel[ringIndex] = level
            ringIndex = ringIndex + 1 == delay ? 0 : ringIndex + 1

            if curve.threshold != thresholdTarget || curve.ratio != ratioTarget || curve.range != rangeTarget {
                threshold.step(to: thresholdTarget, smoothing)
                ratio.step(to: ratioTarget, smoothing)
                range.step(to: rangeTarget, smoothing)
                curve = ExpanderCurve(threshold: threshold.value, ratio: ratio.value, range: range.value)
                lastPeak = -1
            }
            let detected = looksAhead ? level : delayedLevel
            highest = max(highest, detected)
            let peak = peakWindow.push(detected)
            if peak != lastPeak {
                lastPeak = peak
                wanted = curve.gain(at: peak > 1e-10 ? 20 * log10(Double(peak)) : Self.silence)
            }

            // Up over ATTACK; down after HOLD, over RELEASE.
            if wanted >= gain {
                holdLeft = holdFrames
                if wanted > gain {
                    gain += (wanted - gain) * attack
                    if wanted - gain < 1e-3 { gain = wanted }
                    factor = Self.factor(gain)
                }
            } else if holdLeft > 0 {
                holdLeft -= 1
            } else {
                gain += (wanted - gain) * release
                if gain - wanted < 1e-3 { gain = wanted }
                factor = Self.factor(gain)
            }

            var outLeft = factor == 1 ? delayedLeft : delayedLeft * factor
            var outRight = factor == 1 ? delayedRight : delayedRight * factor
            bypass.step(to: bypassed, fadeStep)
            if bypass.value > 0 {
                outLeft += (delayedLeft - outLeft) * bypass.value
                outRight += (delayedRight - outRight) * bypass.value
                if bypass.value == 1 {
                    outLeft = delayedLeft
                    outRight = delayedRight
                }
            }
            outputLeft[frame] = outLeft
            outputRight?[frame] = outRight
        }

        self.gain = gain
        self.factor = factor
        self.holdLeft = holdLeft
        self.ringIndex = ringIndex
        readings[0] = highest
        readings[1] = bypassed ? 0 : Float(gain)
        meterPeaks.recordOutput(outputLeft, outputRight ?? outputLeft, frameCount)
    }

    private static func factor(_ decibels: Double) -> Float {
        decibels == 0 ? 1 : Float(pow(10, decibels / 20))
    }
}
