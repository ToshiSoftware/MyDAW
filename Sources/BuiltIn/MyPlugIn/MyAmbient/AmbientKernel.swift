import AudioToolbox
import Foundation
#if canImport(MyPlugInCore)
import MyPlugInCore
#endif

/// A ring whose first `guardFrames` samples are repeated after its end, so
/// a chunk can always be read in one piece.
private final class AmbientRing {
    static let guardFrames = AmbientKernel.chunkSize
    private(set) var memory = UnsafeMutablePointer<Float>.allocate(capacity: 1)
    private(set) var mask = 0
    private var capacity = 1

    func prepare(frames: Int) {
        memory.deallocate()
        var size = 1
        while size < frames + 2 * Self.guardFrames { size <<= 1 }
        mask = size - 1
        capacity = size + Self.guardFrames
        memory = .allocate(capacity: capacity)
        clear()
    }

    func clear() { memory.initialize(repeating: 0, count: capacity) }

    @inline(__always)
    func write(_ value: Float, at time: Int) {
        let index = time & mask
        memory[index] = value
        if index < Self.guardFrames { memory[mask + 1 + index] = value }
    }

    /// The chunk that starts `delay` before `time`.
    @inline(__always)
    func read(_ time: Int, delay: Int) -> UnsafePointer<Float> {
        UnsafePointer(memory + ((time - delay) & mask))
    }

    deinit { memory.deallocate() }
}

/// Smears each reflection over a few ms, as an uneven wall does.
private struct AmbientDiffuser {
    private static let gain: Float = 0.5
    private var memory: [Float] = [0]
    private var index = 0

    mutating func prepare(frames: Int) {
        memory = [Float](repeating: 0, count: max(1, frames))
        index = 0
    }

    mutating func clear() {
        for index in memory.indices { memory[index] = 0 }
    }

    @inline(__always)
    mutating func process(_ input: Float) -> Float {
        let delayed = memory[index]
        let fed = input + Self.gain * delayed
        memory[index] = fed
        index = index + 1 == memory.count ? 0 : index + 1
        return delayed - Self.gain * fed
    }
}

/// 2nd-order Butterworth high-pass (TPT state variable filter).
private struct AmbientLowCut {
    private var state1 = 0.0, state2 = 0.0

    mutating func clear() { state1 = 0; state2 = 0 }

    @inline(__always)
    mutating func process(_ input: Float, _ g: Double, _ scale: Double) -> Float {
        let high = (Double(input) - (2.0.squareRoot() + g) * state1 - state2) * scale
        let band = g * high + state1
        state1 = g * high + band
        let low = g * band + state2
        state2 = g * band + low
        return Float(high)
    }

    mutating func flush() {
        if abs(state1) < 1e-20 { state1 = 0 }
        if abs(state2) < 1e-20 { state2 = 0 }
    }
}

/// The whole MyAmbient signal path, independent of Audio Unit APIs:
///
///     input ─┬──────────────────────────────────────────────────── + ─ output
///            └─ LOW CUT ─ early reflections ─ diffusers ─┬─ + ─ WIDTH ─ ROOM ─┘
///                                                        └─ tail ─┘
///
/// The dry sound is never touched and nothing is delayed (no latency). The
/// room is an `AmbientRoom`: 24 taps for each output in three groups, each
/// with a wall's low-pass; two short all-pass diffusers for each side; and
/// an 8-line feedback delay network fed by the diffused reflections, so the
/// tail grows out of them. A changed setting crossfades every tap and delay
/// line from the old place to the new one (40 ms): no clicks, no bent pitch,
/// and the tail rings on.
///
/// With ROOM off, or after the room has died away in silence, nothing is
/// computed.
///
/// Threading: `prepare` and `reset` while not rendering, `process` on the
/// render thread, targets and flags from any thread.
public final class AmbientKernel: MyFXKernel {
    static let chunkSize = 32
    private static let changeSeconds = 0.04
    private static let glideSeconds = 0.02
    private static let fadeSeconds = 0.01
    /// Input below this (-180 dB) counts as silence.
    private static let silence: Float = 1e-9

    public private(set) var sampleRate = 48_000.0

    private let targets = UnsafeMutablePointer<Float>.allocate(capacity: AmbientParameter.addressCount)
    private let resetRequests = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
    private let bypassFlag = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
    private let meterPeaks = MyFXMeterPeaks()
    private var handledResets: Int32 = 0
    private var isPrepared = false

    // Two sets (the room now and the one before), each: left taps, right taps.
    private static let setTaps = 2 * AmbientRoom.maximumTaps
    private let tapDelays = UnsafeMutablePointer<Int>.allocate(capacity: 2 * setTaps)
    private let tapGains = UnsafeMutablePointer<Float>.allocate(capacity: 2 * setTaps)
    private let tapNear = UnsafeMutablePointer<Bool>.allocate(capacity: 2 * setTaps)
    private let tapBands = UnsafeMutablePointer<Int>.allocate(capacity: 2 * setTaps)
    private let tapCounts = UnsafeMutablePointer<Int>.allocate(capacity: 2)
    private let lineDelays = UnsafeMutablePointer<Int>.allocate(capacity: 2 * AmbientRoom.lines)
    private let lineGains = UnsafeMutablePointer<Float>.allocate(capacity: 2 * AmbientRoom.lines)
    private let tailFeeds = UnsafeMutablePointer<Float>.allocate(capacity: 2)
    private var currentSet = 0
    private var fadeLeft = 0
    private var fadeLength = 1
    private var room = AmbientRoom(AmbientRoom.Settings(), sampleRate: 48_000)

    // Chunk buffers: [set][side][band][frame], and the lines' reads.
    private let sums = UnsafeMutablePointer<Float>.allocate(capacity: 2 * 2 * 3 * chunkSize)
    /// The room's sound for one chunk, left and right in turn.
    private let wet = UnsafeMutablePointer<Float>.allocate(capacity: 2 * chunkSize)
    private let reads = UnsafeMutablePointer<SIMD8<Float>>.allocate(capacity: 2 * chunkSize)

    // Render-thread state.
    private let inputRings = [AmbientRing(), AmbientRing()]
    private let lineRings = (0..<AmbientRoom.lines).map { _ in AmbientRing() }
    private var time = 0
    private var bandCoefficients = SIMD4<Float>()
    private var bandStates = (SIMD4<Float>(), SIMD4<Float>())
    private var poles = SIMD8<Float>()
    private var lineStates = SIMD8<Float>()
    private var diffusers = [AmbientDiffuser(), AmbientDiffuser(), AmbientDiffuser(), AmbientDiffuser()]
    private var lowCuts = (AmbientLowCut(), AmbientLowCut())
    private var lowCut = MyFXGlide()
    private var level = MyFXGlide()
    private var width = MyFXGlide()
    private var roomOnly = MyFXFade()
    private var bypass = MyFXFade()
    /// Lets the input into a room that was switched off: begun in the
    /// middle of a sound, every reflection would start with a click.
    private var feed = MyFXFade(1)
    private var smoothing = 0.0
    private var chunkSmoothing = 0.0
    private var fadeStep: Float = 0
    private var silentFrames = 0
    /// All room memory is zero and stays so until there is input.
    private var isEmpty = true

    public init() {
        targets.initialize(repeating: 0, count: AmbientParameter.addressCount)
        for parameter in AmbientParameter.allCases {
            targets[parameter.rawValue] = parameter.defaultValue
        }
        resetRequests.initialize(to: 0)
        bypassFlag.initialize(to: 0)
        tapDelays.initialize(repeating: 0, count: 2 * Self.setTaps)
        tapGains.initialize(repeating: 0, count: 2 * Self.setTaps)
        tapNear.initialize(repeating: true, count: 2 * Self.setTaps)
        tapBands.initialize(repeating: 0, count: 2 * Self.setTaps)
        tapCounts.initialize(repeating: 0, count: 2)
        lineDelays.initialize(repeating: 0, count: 2 * AmbientRoom.lines)
        lineGains.initialize(repeating: 0, count: 2 * AmbientRoom.lines)
        tailFeeds.initialize(repeating: 0, count: 2)
        sums.initialize(repeating: 0, count: 12 * Self.chunkSize)
        wet.initialize(repeating: 0, count: 2 * Self.chunkSize)
        reads.initialize(repeating: SIMD8(), count: 2 * Self.chunkSize)
    }

    deinit {
        targets.deallocate()
        resetRequests.deallocate()
        bypassFlag.deallocate()
        tapDelays.deallocate()
        tapGains.deallocate()
        tapNear.deallocate()
        tapBands.deallocate()
        tapCounts.deallocate()
        lineDelays.deallocate()
        lineGains.deallocate()
        tailFeeds.deallocate()
        sums.deallocate()
        reads.deallocate()
        wet.deallocate()
    }

    // MARK: Control (any thread)

    public func setTarget(_ parameter: AmbientParameter, _ value: Float) {
        targets[parameter.rawValue] = parameter.clamped(value)
    }

    public func target(_ parameter: AmbientParameter) -> Float {
        targets[parameter.rawValue]
    }

    public func applyParameter(_ address: AUParameterAddress, _ value: AUValue) {
        guard let parameter = AmbientParameter(rawValue: Int(address)) else { return }
        setTarget(parameter, value)
    }

    public func targetValue(_ address: AUParameterAddress) -> AUValue {
        AmbientParameter(rawValue: Int(address)).map(target) ?? 0
    }

    public func requestReset() {
        resetRequests.pointee &+= 1
    }

    public var isBypassed: Bool {
        get { bypassFlag.pointee != 0 }
        set { bypassFlag.pointee = newValue ? 1 : 0 }
    }

    /// The last reflection and the tail's fall by 60 dB.
    public var tailTime: Double {
        let room = AmbientRoom(Self.settings(target), sampleRate: sampleRate)
        return room.last + room.reverbTime
    }

    public func takeMeterPeaks() -> MyFXPeaks {
        meterPeaks.take()
    }

    /// The room's settings from any source of parameter values.
    static func settings(_ value: (AmbientParameter) -> Float) -> AmbientRoom.Settings {
        AmbientRoom.Settings(type: AmbientType(rawValue: Int(value(.type))) ?? .studio,
                             size: Double(value(.size)) / 100, mic: Double(value(.mic)) / 100,
                             decay: Double(value(.decay)) / 100, tone: Double(value(.tone)) / 100)
    }

    // MARK: Setup (not while rendering)

    public func prepare(sampleRate: Double, maximumFrames: Int) {
        self.sampleRate = sampleRate
        for ring in inputRings { ring.prepare(frames: Int(AmbientRoom.latest * sampleRate)) }
        for (line, ring) in lineRings.enumerated() {
            ring.prepare(frames: Int(AmbientRoom.lineSeconds[line] * AmbientRoom.lineScale(size: 1) * sampleRate) + 1)
        }
        for (index, milliseconds) in [0.77, 2.35, 0.93, 2.11].enumerated() {
            diffusers[index].prepare(frames: Int((milliseconds / 1_000 * sampleRate).rounded()))
        }
        fadeLength = max(1, Int(Self.changeSeconds * sampleRate))
        smoothing = MyFXGlide.coefficient(seconds: Self.glideSeconds, sampleRate: sampleRate)
        chunkSmoothing = MyFXGlide.coefficient(seconds: Self.glideSeconds, sampleRate: sampleRate / Double(Self.chunkSize))
        fadeStep = Float(1 / (Self.fadeSeconds * sampleRate))
        isPrepared = true
        reset()
    }

    /// Empties the room and jumps every smoothed value to its target.
    public func reset() {
        clearRoom()
        fadeLeft = 0
        take(AmbientRoom(Self.settings(target), sampleRate: sampleRate))
        lowCut.jump(to: lowCutTarget)
        level.jump(to: levelTarget)
        width.jump(to: Double(target(.width)) / 100)
        roomOnly.jump(to: target(.roomOnly) >= 0.5)
        bypass.jump(to: isBypassed)
        feed.jump(to: true)
        handledResets = resetRequests.pointee
    }

    private func clearRoom() {
        for ring in inputRings { ring.clear() }
        for ring in lineRings { ring.clear() }
        for index in diffusers.indices { diffusers[index].clear() }
        lowCuts.0.clear()
        lowCuts.1.clear()
        bandStates = (SIMD4(), SIMD4())
        lineStates = SIMD8()
        silentFrames = 0
        isEmpty = true
    }

    /// Makes `room` the current set.
    private func take(_ room: AmbientRoom) {
        self.room = room
        currentSet = 1 - currentSet
        let set = currentSet
        let count = room.character.taps
        tapCounts[set] = count
        for side in 0..<2 {
            for index in 0..<count {
                let tap = room.tap(side: side, index)
                let slot = (set * 2 + side) * AmbientRoom.maximumTaps + index
                tapDelays[slot] = Int((tap.time * sampleRate).rounded(.up))
                tapGains[slot] = Float(tap.gain)
                tapNear[slot] = tap.isNear
                tapBands[slot] = tap.band
            }
        }
        for band in 0..<3 { bandCoefficients[band] = Float(room.coefficient(band: band)) }
        for line in 0..<AmbientRoom.lines {
            let loop = room.loop(line)
            lineDelays[set * AmbientRoom.lines + line] = room.lineDelay(line)
            lineGains[set * AmbientRoom.lines + line] = Float(loop.gain)
            poles[line] = Float(loop.pole)
        }
        tailFeeds[set] = Float(room.tailFeed)
    }

    private var levelTarget: Double {
        let value = target(.room)
        return AmbientParameter.room.isOff(value) ? 0 : pow(10, Double(value) / 20)
    }

    /// Off, only what cannot be heard is cut.
    private var lowCutTarget: Double {
        let value = target(.lowCut)
        return AmbientParameter.lowCut.isOff(value) ? 4 : Double(value)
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
        var start = 0
        while start < frameCount {
            let count = min(Self.chunkSize, frameCount - start)
            processChunk(inputLeft + start, inputRight + start, outputLeft + start, outputRight.map { $0 + start }, count)
            start += count
        }
        meterPeaks.recordOutput(outputLeft, outputRight ?? outputLeft, frameCount)
    }

    private func processChunk(_ inputLeft: UnsafePointer<Float>, _ inputRight: UnsafePointer<Float>,
                              _ outputLeft: UnsafeMutablePointer<Float>, _ outputRight: UnsafeMutablePointer<Float>?,
                              _ count: Int) {
        let levelTarget = self.levelTarget
        let widthTarget = Double(target(.width)) / 100
        let isRoomOnly = target(.roomOnly) >= 0.5
        let bypassed = isBypassed

        var isSilent = true
        for frame in 0..<count where abs(inputLeft[frame]) > Self.silence || abs(inputRight[frame]) > Self.silence {
            isSilent = false
            break
        }
        silentFrames = isSilent ? silentFrames + count : 0

        // ROOM off or bypassed: the room is not needed.
        let isUnheard = (level.value == 0 && levelTarget == 0) || (bypassed && bypass.value == 1)
        if isUnheard {
            if !isEmpty { clearRoom() }
            feed.jump(to: false)
        }
        let hasRoom = !isUnheard && !(isEmpty && isSilent)
        if hasRoom {
            renderRoom(inputLeft, inputRight, count)
            // 120 dB below its start: gone.
            if Double(silentFrames) > (room.last + 2 * room.reverbTime + 0.1) * sampleRate { clearRoom() }
        } else if fadeLeft > 0 || room.settings != Self.settings(target) {
            // Nothing rings: change at once.
            fadeLeft = 0
            take(AmbientRoom(Self.settings(target), sampleRate: sampleRate))
        }

        for frame in 0..<count {
            let dryLeft = inputLeft[frame]
            let dryRight = inputRight[frame]
            level.step(to: levelTarget, smoothing)
            width.step(to: widthTarget, smoothing)
            roomOnly.step(to: isRoomOnly, fadeStep)
            bypass.step(to: bypassed, fadeStep)
            var outLeft = dryLeft
            var outRight = dryRight
            if roomOnly.value > 0 {
                outLeft *= 1 - roomOnly.value
                outRight *= 1 - roomOnly.value
            }
            if hasRoom {
                let gain = Float(level.value)
                let mid = 0.5 * (wet[2 * frame] + wet[2 * frame + 1])
                let side = 0.5 * (wet[2 * frame] - wet[2 * frame + 1]) * Float(width.value)
                outLeft += (mid + side) * gain
                outRight += (mid - side) * gain
            }
            if bypass.value == 1 {
                outLeft = dryLeft
                outRight = dryRight
            } else if bypass.value > 0 {
                outLeft += (dryLeft - outLeft) * bypass.value
                outRight += (dryRight - outRight) * bypass.value
            }
            outputLeft[frame] = outLeft
            outputRight?[frame] = outRight
        }
    }

    private func renderRoom(_ inputLeft: UnsafePointer<Float>, _ inputRight: UnsafePointer<Float>, _ count: Int) {
        isEmpty = false
        // The latest settings are taken up when the last change has faded.
        if fadeLeft == 0 {
            let wanted = Self.settings(target)
            if wanted != room.settings {
                take(AmbientRoom(wanted, sampleRate: sampleRate))
                fadeLeft = fadeLength
            }
        }
        lowCut.step(to: lowCutTarget, chunkSmoothing)
        let g = tan(.pi * lowCut.value / sampleRate)
        let scale = 1 / (1 + 2.0.squareRoot() * g + g * g)
        let time = self.time
        for frame in 0..<count {
            feed.step(to: true, fadeStep)
            inputRings[0].write(lowCuts.0.process(inputLeft[frame] * feed.value, g, scale), at: time + frame)
            inputRings[1].write(lowCuts.1.process(inputRight[frame] * feed.value, g, scale), at: time + frame)
        }

        let sets = fadeLeft > 0 ? 2 : 1
        for set in 0..<sets {
            sumTaps(set: set == 0 ? currentSet : 1 - currentSet, into: sums + set * 6 * Self.chunkSize, count)
            readLines(set: set == 0 ? currentSet : 1 - currentSet, into: reads + set * Self.chunkSize, count)
        }

        let fadeScale = 1 / Float(fadeLength)
        let oldFeed = tailFeeds[1 - currentSet]
        let newFeed = tailFeeds[currentSet]
        let coefficients = bandCoefficients
        let poles = self.poles
        let open = SIMD8<Float>(repeating: 1) - poles
        let chunk = Self.chunkSize
        for frame in 0..<count {
            // The old set's share.
            let old = fadeLeft > 0 ? Float(fadeLeft) * fadeScale : 0
            var left = SIMD4<Float>(sums[frame], sums[chunk + frame], sums[2 * chunk + frame], 0)
            var right = SIMD4<Float>(sums[3 * chunk + frame], sums[4 * chunk + frame], sums[5 * chunk + frame], 0)
            var lines = reads[frame]
            var feed = newFeed
            if old > 0 {
                let base = 6 * chunk + frame
                left += (SIMD4(sums[base], sums[base + chunk], sums[base + 2 * chunk], 0) - left) * old
                right += (SIMD4(sums[base + 3 * chunk], sums[base + 4 * chunk], sums[base + 5 * chunk], 0) - right) * old
                lines += (reads[chunk + frame] - lines) * old
                feed += (oldFeed - feed) * old
                fadeLeft -= 1
            }
            bandStates.0 += (left - bandStates.0) * coefficients
            bandStates.1 += (right - bandStates.1) * coefficients
            let earlyLeft = diffusers[1].process(diffusers[0].process(bandStates.0.sum()))
            let earlyRight = diffusers[3].process(diffusers[2].process(bandStates.1.sum()))

            lineStates = lines * open + lineStates * poles
            let tail = lineStates
            // Even lines left, odd lines right, with alternating signs.
            wet[2 * frame] = earlyLeft + (tail[0] - tail[2] + tail[4] - tail[6])
            wet[2 * frame + 1] = earlyRight + (tail[1] - tail[3] + tail[5] - tail[7])
            let fedLeft = 0.5 * feed * earlyLeft
            let fedRight = 0.5 * feed * earlyRight
            let mixed = Self.hadamard(tail) + SIMD8(fedLeft, fedRight, fedLeft, fedRight, fedLeft, fedRight, fedLeft, fedRight)
            for line in 0..<AmbientRoom.lines { lineRings[line].write(mixed[line], at: time + frame) }
        }
        self.time = (time + count) & 0x3fff_ffff

        lowCuts.0.flush()
        lowCuts.1.flush()
        bandStates.0.replace(with: 0, where: (bandStates.0 .< 1e-20) .& (bandStates.0 .> -1e-20))
        bandStates.1.replace(with: 0, where: (bandStates.1 .< 1e-20) .& (bandStates.1 .> -1e-20))
        lineStates.replace(with: 0, where: (lineStates .< 1e-20) .& (lineStates .> -1e-20))
    }

    /// Adds up a set's reflections: left bands 0 to 2, then right.
    private func sumTaps(set: Int, into sums: UnsafeMutablePointer<Float>, _ count: Int) {
        sums.update(repeating: 0, count: 6 * Self.chunkSize)
        for side in 0..<2 {
            for index in 0..<tapCounts[set] {
                let slot = (set * 2 + side) * AmbientRoom.maximumTaps + index
                let source = inputRings[tapNear[slot] ? side : 1 - side].read(time, delay: tapDelays[slot])
                let sum = sums + (side * 3 + tapBands[slot]) * Self.chunkSize
                let gain = tapGains[slot]
                for frame in 0..<count { sum[frame] += gain * source[frame] }
            }
        }
    }

    private func readLines(set: Int, into reads: UnsafeMutablePointer<SIMD8<Float>>, _ count: Int) {
        reads.withMemoryRebound(to: Float.self, capacity: AmbientRoom.lines * count) { lanes in
            for line in 0..<AmbientRoom.lines {
                let slot = set * AmbientRoom.lines + line
                let source = lineRings[line].read(time, delay: lineDelays[slot])
                let gain = lineGains[slot]
                for frame in 0..<count { lanes[AmbientRoom.lines * frame + line] = gain * source[frame] }
            }
        }
    }

    /// Mixes the lines without changing their energy.
    @inline(__always)
    private static func hadamard(_ value: SIMD8<Float>) -> SIMD8<Float> {
        var value = value
        for _ in 0..<3 {
            let even = value.evenHalf, odd = value.oddHalf
            value = SIMD8(lowHalf: even + odd, highHalf: even - odd)
        }
        return value * 0.353_553_39
    }
}
