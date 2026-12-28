import AudioToolbox
import Foundation
#if canImport(MyPlugInCore)
import MyPlugInCore
#endif

/// The filters of one channel: LOW CUT (6 dB/oct) before the clipper, the
/// DC blocker after it, TONE (12 dB/oct low-pass) at the end. Each is
/// mixed in by its fade, which is 0 while it is off.
struct OverDriveFilters {
    private var lowCutState = 0.0
    private var blockerState = 0.0
    private var tone1 = 0.0
    private var tone2 = 0.0

    @inline(__always)
    mutating func lowCut(_ x: Float, _ coefficient: Double, _ mix: Float) -> Float {
        lowCutState += (Double(x) - lowCutState) * coefficient
        return x - Float(lowCutState) * mix
    }

    @inline(__always)
    mutating func blockDC(_ x: Float, _ coefficient: Double, _ mix: Float) -> Float {
        blockerState += (Double(x) - blockerState) * coefficient
        return x - Float(blockerState) * mix
    }

    /// Butterworth low-pass as a trapezoidal state variable filter: steady
    /// while its frequency moves. `g` = tan(pi f / fs).
    @inline(__always)
    mutating func tone(_ x: Float, _ g: Double, _ mix: Float) -> Float {
        let k = 2.0.squareRoot()
        let high = (Double(x) - (k + g) * tone1 - tone2) / (1 + g * (g + k))
        let band = g * high + tone1
        let low = g * band + tone2
        tone1 = g * high + band
        tone2 = g * band + low
        return x + (Float(low) - x) * mix
    }

    mutating func clearLowCut() { lowCutState = 0 }
    mutating func clearBlocker() { blockerState = 0 }
    mutating func clearTone() {
        tone1 = 0
        tone2 = 0
    }
}

/// The whole MyOverDrive signal path, independent of Audio Unit APIs:
///
///     input ─┬─ LOW CUT ─ GAIN ─ clip (4x) ─ DC blocker ─ CRUSH ─ TONE ─ LEVEL ─ × MIX ─┬─ output
///            └─ delay (the 4x filters' latency) ───────────────────────── × (1 - MIX) ──┘
///
/// The dry sound is delayed as much as the clipped one, so the two add up
/// in phase; the latency is reported and stays the same while bypassed.
/// CRUSH runs at the project's rate: the aliasing it makes is the effect.
/// Filters that are off, and the DC blocker without ASYM, are not computed.
///
/// Threading: `prepare` and `reset` while not rendering, `process` on the
/// render thread; targets, flags and readings are single aligned words
/// written from either side.
public final class OverDriveKernel: MyFXKernel {
    private static let glideSeconds = 0.02
    private static let fadeSeconds = 0.01
    private static let blockerFrequency = 10.0

    public private(set) var sampleRate = 48_000.0

    private let targets = UnsafeMutablePointer<Float>.allocate(capacity: OverDriveParameter.addressCount)
    private let resetRequests = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
    private let bypassFlag = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
    /// Highest level going into GAIN since the editor last asked.
    private let driveReading = UnsafeMutablePointer<Float>.allocate(capacity: 1)
    private let meterPeaks = MyFXMeterPeaks()
    private var handledResets: Int32 = 0
    private var isPrepared = false

    // Render-thread state.
    private let oversamplerLeft = OverDriveOversampler()
    private let oversamplerRight = OverDriveOversampler()
    private var filtersLeft = OverDriveFilters()
    private var filtersRight = OverDriveFilters()
    private var dryLeft = [Float](repeating: 0, count: OverDriveOversampler.latency)
    private var dryRight = [Float](repeating: 0, count: OverDriveOversampler.latency)
    private var ringIndex = 0
    /// Sample and hold: 1 or more takes a new sample.
    private var holdPhase = 1.0
    private var heldLeft: Float = 0
    private var heldRight: Float = 0

    private var gain = MyFXGlide(1)
    private var threshold = MyFXGlide(1)
    private var softness = MyFXGlide()
    private var asymmetry = MyFXGlide()
    private var level = MyFXGlide(1)
    private var mix = MyFXGlide(1)
    /// Natural logarithms of the frequencies.
    private var lowCut = MyFXGlide()
    private var tone = MyFXGlide()
    private var lowCutCoefficient = 0.0
    private var toneCoefficient = 0.0
    private var blockerCoefficient = 0.0
    private var lowCutFade = MyFXFade()
    private var toneFade = MyFXFade()
    private var blockerFade = MyFXFade()
    private var crushFade = MyFXFade()
    private var bypass = MyFXFade()
    private var smoothing = 0.0
    private var fadeStep: Float = 0

    public init() {
        targets.initialize(repeating: 0, count: OverDriveParameter.addressCount)
        for parameter in OverDriveParameter.allCases {
            targets[parameter.rawValue] = parameter.defaultValue
        }
        resetRequests.initialize(to: 0)
        bypassFlag.initialize(to: 0)
        driveReading.initialize(to: 0)
    }

    deinit {
        targets.deallocate()
        resetRequests.deallocate()
        bypassFlag.deallocate()
        driveReading.deallocate()
    }

    // MARK: Control (any thread)

    public func setTarget(_ parameter: OverDriveParameter, _ value: Float) {
        targets[parameter.rawValue] = parameter.clamped(value)
    }

    public func target(_ parameter: OverDriveParameter) -> Float {
        targets[parameter.rawValue]
    }

    public func applyParameter(_ address: AUParameterAddress, _ value: AUValue) {
        guard let parameter = OverDriveParameter(rawValue: Int(address)) else { return }
        setTarget(parameter, value)
    }

    public func targetValue(_ address: AUParameterAddress) -> AUValue {
        OverDriveParameter(rawValue: Int(address)).map(target) ?? 0
    }

    public func requestReset() {
        resetRequests.pointee &+= 1
    }

    public var isBypassed: Bool {
        get { bypassFlag.pointee != 0 }
        set { bypassFlag.pointee = newValue ? 1 : 0 }
    }

    public var tailTime: Double { 0 }

    public var latencySamples: Int { OverDriveOversampler.latency }

    public func takeMeterPeaks() -> MyFXPeaks {
        meterPeaks.take()
    }

    /// Highest level going into GAIN since the last call (linear).
    public func takeDriveLevel() -> Float {
        let taken = driveReading.pointee
        driveReading.pointee = 0
        return taken
    }

    // MARK: Setup (not while rendering)

    public func prepare(sampleRate: Double, maximumFrames: Int) {
        self.sampleRate = sampleRate
        smoothing = MyFXGlide.coefficient(seconds: Self.glideSeconds, sampleRate: sampleRate)
        fadeStep = Float(1 / (Self.fadeSeconds * sampleRate))
        blockerCoefficient = onePole(Self.blockerFrequency)
        isPrepared = true
        reset()
    }

    /// Clears the audio state and jumps every smoothed value to its target.
    public func reset() {
        oversamplerLeft.reset()
        oversamplerRight.reset()
        filtersLeft = OverDriveFilters()
        filtersRight = OverDriveFilters()
        for index in dryLeft.indices {
            dryLeft[index] = 0
            dryRight[index] = 0
        }
        ringIndex = 0
        holdPhase = 1
        heldLeft = 0
        heldRight = 0
        gain.jump(to: Self.linear(target(.gain)))
        threshold.jump(to: Self.linear(target(.threshold)))
        softness.jump(to: Double(target(.softness)) / 100)
        asymmetry.jump(to: Double(target(.asymmetry)) / 100)
        level.jump(to: Self.linear(target(.level)))
        mix.jump(to: Double(target(.mix)) / 100)
        lowCut.jump(to: log(Double(target(.lowCut))))
        tone.jump(to: log(Double(target(.tone))))
        lowCutCoefficient = onePole(exp(lowCut.value))
        toneCoefficient = prewarped(exp(tone.value))
        lowCutFade.jump(to: !OverDriveParameter.lowCut.isOff(target(.lowCut)))
        toneFade.jump(to: !OverDriveParameter.tone.isOff(target(.tone)))
        blockerFade.jump(to: target(.asymmetry) > 0)
        crushFade.jump(to: target(.crushOn) >= 0.5)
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

        let isStereo = outputRight != nil
        let gainTarget = Self.linear(target(.gain))
        let thresholdTarget = Self.linear(target(.threshold))
        let softnessTarget = Double(target(.softness)) / 100
        let asymmetryTarget = Double(target(.asymmetry)) / 100
        let levelTarget = Self.linear(target(.level))
        let mixTarget = Double(target(.mix)) / 100
        let lowCutTarget = log(Double(target(.lowCut)))
        let toneTarget = log(Double(target(.tone)))
        let cutsLow = !OverDriveParameter.lowCut.isOff(target(.lowCut))
        let cutsHigh = !OverDriveParameter.tone.isOff(target(.tone))
        let crushes = target(.crushOn) >= 0.5
        let quantizer = OverDriveQuantizer(bits: Int(target(.crushBits)))
        let holdStep = min(1, Double(target(.crushRate)) / sampleRate)
        let bypassed = isBypassed
        var highest = driveReading.pointee

        for frame in 0..<frameCount {
            let inLeft = inputLeft[frame]
            let inRight = inputRight[frame]
            let delayedLeft = dryLeft[ringIndex]
            let delayedRight = dryRight[ringIndex]
            dryLeft[ringIndex] = inLeft
            dryRight[ringIndex] = inRight
            ringIndex = ringIndex + 1 == OverDriveOversampler.latency ? 0 : ringIndex + 1

            gain.step(to: gainTarget, smoothing)
            threshold.step(to: thresholdTarget, smoothing)
            softness.step(to: softnessTarget, smoothing)
            asymmetry.step(to: asymmetryTarget, smoothing)
            level.step(to: levelTarget, smoothing)
            mix.step(to: mixTarget, smoothing)
            if lowCut.value != lowCutTarget {
                lowCut.step(to: lowCutTarget, smoothing)
                lowCutCoefficient = onePole(exp(lowCut.value))
            }
            if tone.value != toneTarget {
                tone.step(to: toneTarget, smoothing)
                toneCoefficient = prewarped(exp(tone.value))
            }
            lowCutFade.step(to: cutsLow, fadeStep)
            toneFade.step(to: cutsHigh, fadeStep)
            blockerFade.step(to: asymmetryTarget > 0 || asymmetry.value > 0, fadeStep)
            crushFade.step(to: crushes, fadeStep)
            bypass.step(to: bypassed, fadeStep)

            // LOW CUT and GAIN.
            var left = inLeft
            var right = inRight
            if lowCutFade.value > 0 {
                left = filtersLeft.lowCut(left, lowCutCoefficient, lowCutFade.value)
                if isStereo { right = filtersRight.lowCut(right, lowCutCoefficient, lowCutFade.value) }
            } else {
                filtersLeft.clearLowCut()
                filtersRight.clearLowCut()
            }
            highest = max(highest, abs(left), isStereo ? abs(right) : 0)
            let drive = Float(gain.value)

            // Clip.
            let shaper = OverDriveShaper(ceiling: Float(threshold.value), softness: Float(softness.value),
                                         asymmetry: Float(asymmetry.value))
            left = oversamplerLeft.process(left * drive, shaper)
            if isStereo { right = oversamplerRight.process(right * drive, shaper) }
            if blockerFade.value > 0 {
                left = filtersLeft.blockDC(left, blockerCoefficient, blockerFade.value)
                if isStereo { right = filtersRight.blockDC(right, blockerCoefficient, blockerFade.value) }
            } else {
                filtersLeft.clearBlocker()
                filtersRight.clearBlocker()
            }

            // CRUSH: hold samples at RATE, round them to BITS.
            if crushFade.value > 0 {
                if holdPhase >= 1 {
                    holdPhase -= 1
                    heldLeft = left
                    heldRight = right
                }
                holdPhase += holdStep
                let mix = crushFade.value
                left += (quantizer(heldLeft, ceiling: shaper.ceiling) - left) * mix
                if isStereo { right += (quantizer(heldRight, ceiling: shaper.ceiling) - right) * mix }
            } else {
                holdPhase = 1
            }

            if toneFade.value > 0 {
                left = filtersLeft.tone(left, toneCoefficient, toneFade.value)
                if isStereo { right = filtersRight.tone(right, toneCoefficient, toneFade.value) }
            } else {
                filtersLeft.clearTone()
                filtersRight.clearTone()
            }

            // MIX with the delayed input.
            let wet = Float(level.value * mix.value)
            let dry = Float(1 - mix.value)
            left = delayedLeft * dry + left * wet
            right = delayedRight * dry + right * wet
            if bypass.value > 0 {
                left += (delayedLeft - left) * bypass.value
                right += (delayedRight - right) * bypass.value
                if bypass.value == 1 {
                    left = delayedLeft
                    right = delayedRight
                }
            }
            outputLeft[frame] = left
            outputRight?[frame] = right
        }

        driveReading.pointee = highest
        meterPeaks.recordOutput(outputLeft, outputRight ?? outputLeft, frameCount)
    }

    // MARK: Private

    private func onePole(_ frequency: Double) -> Double {
        1 - exp(-2 * .pi * frequency / sampleRate)
    }

    private func prewarped(_ frequency: Double) -> Double {
        tan(.pi * min(frequency, 0.45 * sampleRate) / sampleRate)
    }

    private static func linear(_ decibels: Float) -> Double {
        pow(10, Double(decibels) / 20)
    }
}
