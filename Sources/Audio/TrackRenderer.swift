import AVFoundation
import AudioToolbox

@_silgen_name("MyDAWAtomicLoad64")
private func atomicLoad(_ pointer: UnsafePointer<Int64>) -> Int64

@_silgen_name("MyDAWAtomicStore64")
private func atomicStore(_ pointer: UnsafeMutablePointer<Int64>, _ value: Int64)

@_silgen_name("MyDAWMemoryFence")
private func memoryFence()

@_silgen_name("MyDAWARAEditorRender")
private func araEditorRender(
    _ editor: OpaquePointer, _ frames: Int32, _ isPlaying: Int32, _ position: Double,
    _ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>) -> Int32

/// What one track plays, copied from its clips on the main thread so the
/// streaming thread never touches them.
struct TrackPlaybackPlan: @unchecked Sendable {
    struct Piece {
        let start: Double
        let end: Double
        /// Needs a per-sample envelope (fades, crossfades).
        let isShaped: Bool
    }

    struct Clip {
        let id: UUID
        let fileURL: URL
        let startTime: Double
        let sourceStartTime: Double
        let gain: Double
        /// Fades and crossfades, prepared once for per-sample use.
        let envelope: ClipLayering.Envelope?
        /// The audible parts (hidden ones are left out), in timeline seconds.
        let pieces: [Piece]
    }

    var clips: [Clip] = []

    /// Mixes the clips' audio from output-rate frame `blockStart` on into
    /// `left` and `right`, which are cleared first. Playback and the audio
    /// copied from a take are both made here, so they sound the same.
    fileprivate func mix(
        from blockStart: Int64,
        count frameCount: Int,
        rate: Double,
        left outLeft: UnsafeMutablePointer<Float>,
        right outRight: UnsafeMutablePointer<Float>,
        scratchLeft: UnsafeMutablePointer<Float>,
        scratchRight: UnsafeMutablePointer<Float>,
        reader: (URL) -> ClipReader?
    ) {
        outLeft.update(repeating: 0, count: frameCount)
        outRight.update(repeating: 0, count: frameCount)
        let blockEnd = blockStart + Int64(frameCount)
        func frame(_ seconds: Double) -> Int64 { Int64(saturating: (seconds * rate).rounded()) }

        for clip in clips {
            let offset = frame(clip.sourceStartTime - clip.startTime)
            for piece in clip.pieces {
                let start = max(frame(piece.start), blockStart)
                let end = min(frame(piece.end), blockEnd)
                guard end > start else { continue }
                let count = Int(end - start)
                guard let reader = reader(clip.fileURL) else { continue }
                let filled = reader.read(from: start + offset, count: count, left: scratchLeft, right: scratchRight)
                let destination = Int(start - blockStart)
                for index in 0..<filled {
                    let gain: Double
                    if piece.isShaped, let envelope = clip.envelope {
                        gain = clip.gain * envelope.gain(at: Double(start + Int64(index)) / rate)
                    } else {
                        gain = clip.gain
                    }
                    outLeft[destination + index] += scratchLeft[index] * Float(gain)
                    outRight[destination + index] += scratchRight[index] * Float(gain)
                }
            }
        }
    }

    /// The track's unmuted clips (its soloed take's, if any) whose files exist, with the parts covered
    /// by upper clips left out (see `ClipLayering`).
    @MainActor
    static func make(for track: AudioTrack) -> TrackPlaybackPlan {
        let loaded = track.playedClips.filter { !$0.isFileMissing }
        let spans = ClipLayering.spans(for: loaded)
        var clips: [Clip] = []
        for clip in loaded where !clip.isMuted {
            let pieces = ClipLayering.segments(spans, clip: clip.id)
                .filter { $0.kind != .hidden }
                .map { Piece(start: $0.start, end: $0.end, isShaped: $0.kind == .shaped) }
            guard !pieces.isEmpty else { continue }
            clips.append(Clip(
                id: clip.id,
                fileURL: clip.fileURL,
                startTime: clip.startTime,
                sourceStartTime: clip.sourceStartTime,
                gain: pow(10.0, clip.gainDB / 20.0),
                envelope: ClipLayering.Envelope(spans, clip: clip.id),
                pieces: pieces
            ))
        }
        return TrackPlaybackPlan(clips: clips)
    }
}

extension TrackPlaybackPlan {
    /// The clip that alone fills the range and plays untouched there (no
    /// fade, gain or overlap); its file can be used as it is.
    func untouchedClip(from start: Double, to end: Double, tolerance: Double) -> Clip? {
        let heard = clips.flatMap { clip in
            clip.pieces.filter { $0.end > start + tolerance && $0.start < end - tolerance }.map { (clip, $0) }
        }
        guard heard.count == 1, let (clip, piece) = heard.first,
              !piece.isShaped, clip.gain == 1,
              piece.start <= start + tolerance, piece.end >= end - tolerance else { return nil }
        return clip
    }

    /// Writes what the range sounds like to a new 32-bit float WAV at `rate`,
    /// silence included; mono when every file heard in it is mono.
    func write(from start: Double, to end: Double, rate: Double, destination: URL) throws {
        let first = Int64(saturating: (start * rate).rounded())
        // One frame more than the range, so that rounding never leaves the
        // file shorter than the clip that uses it.
        let last = Int64(saturating: (end * rate).rounded()) + 1
        let blockFrames = TrackRenderer.blockFrames

        // Opened beforehand: playback skips a file it cannot read, but here
        // that would leave silence in the new file unnoticed.
        var readers: [URL: ClipReader] = [:]
        for clip in clips where clip.pieces.contains(where: { $0.end > start && $0.start < end }) {
            guard readers[clip.fileURL] == nil else { continue }
            guard let reader = ClipReader(url: clip.fileURL, outputRate: rate, capacity: blockFrames) else {
                throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: clip.fileURL.path])
            }
            readers[clip.fileURL] = reader
        }
        let channelCount: AVAudioChannelCount = readers.values.allSatisfy { $0.channelCount == 1 } ? 1 : 2
        // A WAV file holds 4 GB; past that this would only fill the disk.
        guard last - first < Int64(UInt32.max - 65_536) / Int64(4 * channelCount) else {
            throw NSError(domain: "MyDAW.Audio", code: 1, userInfo: [
                NSLocalizedDescriptionKey: String(localized: "The range is too long for one audio file (4 GB).")
            ])
        }

        let output = try AVAudioFile(
            forWriting: destination,
            settings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: rate,
                AVNumberOfChannelsKey: channelCount,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ],
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let stereo = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        guard let buffer = AVAudioPCMBuffer(pcmFormat: output.processingFormat, frameCapacity: AVAudioFrameCount(blockFrames)),
              let mixed = AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: AVAudioFrameCount(blockFrames)),
              let scratch = AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: AVAudioFrameCount(blockFrames)),
              let out = buffer.floatChannelData, let mix = mixed.floatChannelData,
              let spare = scratch.floatChannelData else {
            throw CocoaError(.fileWriteUnknown)
        }
        var position = first
        while position < last {
            let count = Int(min(Int64(blockFrames), last - position))
            self.mix(from: position, count: count, rate: rate, left: mix[0], right: mix[1],
                     scratchLeft: spare[0], scratchRight: spare[1]) { readers[$0] }
            for channel in 0..<Int(channelCount) {
                out[channel].update(from: mix[channel], count: count)
            }
            buffer.frameLength = AVAudioFrameCount(count)
            try output.write(from: buffer)
            position += Int64(count)
        }
    }
}

/// Plays one track's clips through an `AVAudioSourceNode`.
///
/// The render thread only copies samples out of blocks that `TrackStreamer`
/// has read from disk and mixed ahead of the playhead (about four seconds).
/// So starting the transport needs no per-clip player and no call that
/// blocks on the engine (each `AVAudioPlayerNode.play(at:)` waited a render
/// cycle and held the engine meanwhile), and an edit during playback is
/// heard once the blocks ahead have been read again.
///
/// Frames count the transport clock at the output rate, which is the song
/// position from the timeline's zero until a repeated range turns back (see
/// `TransportLoop`: only the mixing of the blocks knows about it). Block
/// `k` holds frames `k * blockFrames ..< (k + 1) * blockFrames` in slot
/// `k % slotCount`. A slot is guarded by a sequence number (odd while it is
/// written), so the render thread never waits and never plays a torn block.
final class TrackRenderer: @unchecked Sendable {
    static let blockShift: Int64 = 12
    static let blockFrames = 1 << 12
    static let slotCount = 48

    let sampleRate: Double
    private(set) var node: AVAudioSourceNode!

    // Shared with the render thread (atomic loads and stores only).
    private enum Field: Int {
        case running, anchorGeneration, anchorHost, anchorFrame, renderFrom
        case muted, lastRendered, underruns, resetDone
        case loopSequence, loopOffset, loopStart, loopEnd
        case preview
        static let count = 14
    }
    private let fields = UnsafeMutablePointer<Int64>.allocate(capacity: Field.count)
    private let sequences = UnsafeMutablePointer<Int64>.allocate(capacity: TrackRenderer.slotCount)
    private let blockIDs = UnsafeMutablePointer<Int64>.allocate(capacity: TrackRenderer.slotCount)
    private let left = UnsafeMutablePointer<Float>.allocate(capacity: TrackRenderer.slotCount * TrackRenderer.blockFrames)
    private let right = UnsafeMutablePointer<Float>.allocate(capacity: TrackRenderer.slotCount * TrackRenderer.blockFrames)

    // Render thread only.
    private var renderAnchorGeneration: Int64 = -1
    private var renderAnchorSample: Double = 0
    private var renderGain: Float = 1
    private var renderLoop = TransportLoop.none
    private var renderLoopSequence: Int64 = -1
    private let secondsPerHostTick: Double

    // Written by the main thread, read by the streamer, under `lock`.
    private let lock = NSLock()
    private var plan = TrackPlaybackPlan()
    private var planGeneration = 0
    private var loop = TransportLoop.none
    private var isActive = false
    private var resetRequest: Int64 = 0
    private var resetFrom: Int64 = 0

    // Streamer thread only.
    private var slotPlanGenerations = [Int](repeating: -1, count: TrackRenderer.slotCount)
    private var handledReset: Int64 = 0
    private var writeFrom: Int64 = 0
    private var readers: [URL: ClipReader] = [:]
    private var blockCounter = 0
    private let scratchLeft = UnsafeMutablePointer<Float>.allocate(capacity: TrackRenderer.blockFrames)
    private let scratchRight = UnsafeMutablePointer<Float>.allocate(capacity: TrackRenderer.blockFrames)
    private let seamLeft = UnsafeMutablePointer<Float>.allocate(capacity: TrackRenderer.blockFrames)
    private let seamRight = UnsafeMutablePointer<Float>.allocate(capacity: TrackRenderer.blockFrames)

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        secondsPerHostTick = Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000.0
        fields.initialize(repeating: 0, count: Field.count)
        fields[Field.lastRendered.rawValue] = -1
        fields[Field.loopEnd.rawValue] = .max
        sequences.initialize(repeating: 0, count: Self.slotCount)
        blockIDs.initialize(repeating: -1, count: Self.slotCount)
        left.initialize(repeating: 0, count: Self.slotCount * Self.blockFrames)
        right.initialize(repeating: 0, count: Self.slotCount * Self.blockFrames)
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
        // Weak: the engine may call the node once more after the renderer is
        // released (detached on a track removal or rate change); unowned
        // would then touch freed memory. Without a renderer: silence.
        node = AVAudioSourceNode(format: format) { [weak self] isSilence, timestamp, frameCount, bufferList in
            guard let self else {
                for buffer in UnsafeMutableAudioBufferListPointer(bufferList) {
                    if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
                }
                isSilence.pointee = true
                return noErr
            }
            let status = self.render(isSilence: isSilence, timestamp: timestamp, frameCount: Int(frameCount),
                                     bufferList: bufferList)
            self.addPreview(isSilence: isSilence, frameCount: Int(frameCount), bufferList: bufferList)
            return status
        }
        TrackStreamer.shared.register(self)
    }

    deinit {
        fields.deallocate()
        sequences.deallocate()
        blockIDs.deallocate()
        left.deallocate()
        right.deallocate()
        scratchLeft.deallocate()
        scratchRight.deallocate()
        seamLeft.deallocate()
        seamRight.deallocate()
    }

    private func load(_ field: Field) -> Int64 {
        atomicLoad(fields + field.rawValue)
    }

    private func store(_ field: Field, _ value: Int64) {
        atomicStore(fields + field.rawValue, value)
    }

    // MARK: - Main thread

    /// Takes a new plan; while playing, the blocks ahead are read again.
    func setPlan(_ newPlan: TrackPlaybackPlan) {
        lock.withLock {
            plan = newPlan
            planGeneration += 1
        }
        TrackStreamer.shared.wake()
    }

    /// While playing, the caller sees to it that nothing about to be heard
    /// changes; the blocks ahead are read again.
    func setLoop(_ newLoop: TransportLoop) {
        let isNew = lock.withLock {
            guard loop != newLoop else { return false }
            loop = newLoop
            planGeneration += 1
            return true
        }
        guard isNew else { return }
        let sequence = load(.loopSequence)
        store(.loopSequence, sequence + 1)
        memoryFence()
        store(.loopOffset, newLoop.offset)
        store(.loopStart, newLoop.start)
        store(.loopEnd, newLoop.end)
        memoryFence()
        store(.loopSequence, sequence + 2)
        TrackStreamer.shared.wake()
    }

    /// The window of an ARA plug-in showing clips of this track: a note held
    /// there is heard through the track, and it follows the transport. The
    /// editor's memory is never freed, so an address just replaced is no harm.
    func setPreview(_ editor: OpaquePointer?) {
        store(.preview, Int64(Int(bitPattern: editor)))
    }

    /// Silences the track (the armed track while it records), ramped.
    func setMuted(_ muted: Bool) {
        store(.muted, muted ? 1 : 0)
    }

    /// Stops output and starts reading from `frame` for the next `start`.
    func prepare(renderFrom requestedFrame: Int64) {
        // Never before the start: a negative frame would index the ring
        // buffer below its first slot on the render thread.
        let frame = max(0, requestedFrame)
        store(.running, 0)
        store(.renderFrom, frame)
        store(.lastRendered, -1)
        lock.withLock {
            isActive = true
            resetRequest += 1
            resetFrom = frame
        }
        TrackStreamer.shared.wake()
    }

    /// True once the blocks at the prepared position are ready to play.
    func isReadyToStart(blocks: Int = 2) -> Bool {
        let (request, from) = lock.withLock { (resetRequest, resetFrom) }
        guard load(.resetDone) == request else { return false }
        let first = from >> Self.blockShift
        return (0..<Int64(blocks)).allSatisfy { offset in
            let block = first + offset
            return atomicLoad(blockIDs + Self.slot(block)) == block
        }
    }

    /// True when the next `frames` frames to render are read ahead (the
    /// offline render waits for it; a stopped renderer never is).
    func hasAudioAhead(frames: Int64) -> Bool {
        let (request, from) = lock.withLock { (resetRequest, resetFrom) }
        guard load(.running) != 0, load(.resetDone) == request else { return false }
        let next = load(.lastRendered)
        // Before the start position nothing plays, so nothing is needed yet
        // but the opening.
        let first = max(from, next)
        return ((first >> Self.blockShift)...((first + frames) >> Self.blockShift)).allSatisfy { block in
            atomicLoad(blockIDs + Self.slot(block)) == block
        }
    }

    /// Starts output: timeline frame `anchorFrame` is heard at host time
    /// `anchorHost`; nothing before the prepared frame plays.
    func start(anchorHost: UInt64, anchorFrame: Int64) {
        store(.anchorHost, Int64(bitPattern: anchorHost))
        store(.anchorFrame, anchorFrame)
        store(.anchorGeneration, load(.anchorGeneration) + 1)
        store(.running, 1)
    }

    /// Moves the timeline against the clock (a plug-in latency changed).
    func setAnchorFrame(_ anchorFrame: Int64) {
        store(.anchorFrame, anchorFrame)
    }

    /// Stops output; returns how many render cycles found no block ready.
    @discardableResult
    func stop() -> Int64 {
        store(.running, 0)
        lock.withLock { isActive = false }
        let underruns = load(.underruns)
        store(.underruns, 0)
        TrackStreamer.shared.wake()
        return underruns
    }

    func unregister() {
        stop()
        TrackStreamer.shared.unregister(self)
    }

    private static func slot(_ block: Int64) -> Int {
        Int(block % Int64(slotCount))
    }

    // MARK: - Render thread

    private func render(
        isSilence: UnsafeMutablePointer<ObjCBool>,
        timestamp: UnsafePointer<AudioTimeStamp>,
        frameCount frames: Int,
        bufferList: UnsafeMutablePointer<AudioBufferList>
    ) -> OSStatus {
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        guard buffers.count >= 2,
              let outLeft = buffers[0].mData?.assumingMemoryBound(to: Float.self),
              let outRight = buffers[1].mData?.assumingMemoryBound(to: Float.self) else {
            return noErr
        }
        guard load(.running) != 0 else {
            outLeft.update(repeating: 0, count: frames)
            outRight.update(repeating: 0, count: frames)
            isSilence.pointee = true
            renderGain = load(.muted) != 0 ? 0 : 1
            return noErr
        }

        let time = timestamp.pointee
        let generation = load(.anchorGeneration)
        if generation != renderAnchorGeneration {
            renderAnchorGeneration = generation
            let anchorHost = Double(UInt64(bitPattern: load(.anchorHost)))
            let hostNow = time.mFlags.contains(.hostTimeValid)
                ? Double(time.mHostTime)
                : Double(RenderHostClock.now())
            renderAnchorSample = time.mSampleTime + ((anchorHost - hostNow) * secondsPerHostTick * sampleRate).rounded()
        }
        let firstFrame = load(.anchorFrame) + Int64((time.mSampleTime - renderAnchorSample).rounded())
        // The song position for tempo-synced plug-ins after this track.
        updateRenderLoop()
        HostMusicalContext.shared.reportPlayhead(seconds: Double(renderLoop.position(firstFrame)) / sampleRate)
        let renderFrom = load(.renderFrom)

        var index = 0
        var missing = false
        while index < frames {
            let frame = firstFrame + Int64(index)
            if frame < renderFrom {
                let count = Int(min(Int64(frames - index), renderFrom - frame))
                (outLeft + index).update(repeating: 0, count: count)
                (outRight + index).update(repeating: 0, count: count)
                index += count
                continue
            }
            let block = frame >> Self.blockShift
            let offset = Int(frame & Int64(Self.blockFrames - 1))
            let count = min(frames - index, Self.blockFrames - offset)
            let slot = Self.slot(block)
            let before = atomicLoad(sequences + slot)
            var copied = false
            if before & 1 == 0, atomicLoad(blockIDs + slot) == block {
                let base = slot * Self.blockFrames + offset
                (outLeft + index).update(from: left + base, count: count)
                (outRight + index).update(from: right + base, count: count)
                memoryFence()
                copied = atomicLoad(sequences + slot) == before
            }
            if !copied {
                (outLeft + index).update(repeating: 0, count: count)
                (outRight + index).update(repeating: 0, count: count)
                missing = true
            }
            index += count
        }
        if missing {
            store(.underruns, load(.underruns) + 1)
        }
        store(.lastRendered, firstFrame + Int64(frames))

        // The recording mute, ramped over about 5 ms so it never clicks.
        let target: Float = load(.muted) != 0 ? 0 : 1
        if renderGain != target || target == 0 {
            let step: Float = 1.0 / 256.0
            for frame in 0..<frames {
                renderGain = renderGain < target ? min(target, renderGain + step) : max(target, renderGain - step)
                outLeft[frame] *= renderGain
                outRight[frame] *= renderGain
            }
        }
        return noErr
    }

    private func addPreview(isSilence: UnsafeMutablePointer<ObjCBool>, frameCount frames: Int, bufferList: UnsafeMutablePointer<AudioBufferList>) {
        guard let editor = OpaquePointer(bitPattern: Int(load(.preview))) else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        guard buffers.count >= 2,
              let outLeft = buffers[0].mData?.assumingMemoryBound(to: Float.self),
              let outRight = buffers[1].mData?.assumingMemoryBound(to: Float.self) else { return }
        let isPlaying = load(.running) != 0
        let position = isPlaying ? max(0, renderLoop.position(load(.lastRendered) - Int64(frames))) : 0
        if araEditorRender(editor, Int32(frames), isPlaying ? 1 : 0, Double(position), outLeft, outRight) != 0 { isSilence.pointee = false }
    }

    /// Takes over a changed loop once it is written completely.
    private func updateRenderLoop() {
        let sequence = load(.loopSequence)
        guard sequence != renderLoopSequence, sequence & 1 == 0 else { return }
        memoryFence()
        let loop = TransportLoop(offset: load(.loopOffset), start: load(.loopStart), end: load(.loopEnd))
        memoryFence()
        guard load(.loopSequence) == sequence else { return }
        renderLoop = loop
        renderLoopSequence = sequence
    }

    // MARK: - Streamer thread

    /// Reads and mixes up to a few blocks ahead of the playhead; returns
    /// whether it wrote any (so the streamer comes back without waiting).
    func service() -> Bool {
        let (plan, loop, generation, active, request, from) = lock.withLock {
            (plan, loop, planGeneration, isActive, resetRequest, resetFrom)
        }
        guard active else {
            readers.removeAll()
            return false
        }
        if request != handledReset {
            for slot in 0..<Self.slotCount {
                let sequence = sequences[slot]
                atomicStore(sequences + slot, sequence + 1)
                atomicStore(blockIDs + slot, -1)
                atomicStore(sequences + slot, sequence + 2)
                slotPlanGenerations[slot] = -1
            }
            handledReset = request
            writeFrom = from
            store(.resetDone, request)
        }

        let running = load(.running) != 0
        let rendered = load(.lastRendered)
        let playFrame = running && rendered > writeFrom ? rendered : writeFrom
        let firstBlock = playFrame >> Self.blockShift
        var written = 0
        for block in firstBlock..<(firstBlock + Int64(Self.slotCount - 1)) {
            let slot = Self.slot(block)
            let present = atomicLoad(blockIDs + slot) == block
            if present && slotPlanGenerations[slot] == generation { continue }
            // A block about to be played is not rewritten for an edit: the
            // render thread could meet it half written and play silence.
            if present && running && block < firstBlock + 2 { continue }
            writeBlock(block, slot: slot, plan: plan, loop: loop)
            slotPlanGenerations[slot] = generation
            written += 1
            if written >= 4 { break }
        }
        if written > 0 {
            // Files not needed within the look-ahead are closed again, so a
            // project of hundreds of clips keeps only a few open.
            readers = readers.filter { blockCounter - $0.value.lastUsed <= Self.slotCount }
        }
        return written > 0
    }

    private func writeBlock(_ block: Int64, slot: Int, plan: TrackPlaybackPlan, loop: TransportLoop) {
        blockCounter += 1
        let sequence = sequences[slot]
        atomicStore(sequences + slot, sequence + 1)
        memoryFence()

        let base = slot * Self.blockFrames
        let clock = block << Self.blockShift
        var done = 0
        while done < Self.blockFrames {
            let position = loop.position(clock + Int64(done))
            let count = Int(min(Int64(Self.blockFrames - done), loop.framesLeft(from: position)))
            mix(plan, from: position, count: count, left: left + base + done, right: right + base + done)
            if loop.isRepeating {
                fadeToStart(of: loop, plan: plan, from: position, count: count,
                            left: left + base + done, right: right + base + done)
            }
            done += count
        }

        memoryFence()
        atomicStore(blockIDs + slot, block)
        atomicStore(sequences + slot, sequence + 2)
    }

    private func mix(
        _ plan: TrackPlaybackPlan, from position: Int64, count: Int,
        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>
    ) {
        plan.mix(from: position, count: count, rate: sampleRate, left: left, right: right,
                 scratchLeft: scratchLeft, scratchRight: scratchRight) { url in
            let reader = reader(for: url)
            reader?.lastUsed = blockCounter
            return reader
        }
    }

    /// Before a repeated range turns back, crosses over to what comes before
    /// its start, so the turn does not click and the start itself, often a
    /// drum on the beat, plays untouched.
    private func fadeToStart(
        of loop: TransportLoop, plan: TrackPlaybackPlan, from position: Int64, count: Int,
        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>
    ) {
        let seam = min(Int64((sampleRate * 0.005).rounded()), loop.length / 2)
        let first = max(position, loop.end - seam)
        let frames = Int(position + Int64(count) - first)
        guard frames > 0 else { return }
        mix(plan, from: first - loop.length, count: frames, left: seamLeft, right: seamRight)
        let destination = Int(first - position)
        for index in 0..<frames {
            let gain = Float(first + Int64(index) + 1 - (loop.end - seam)) / Float(seam + 1)
            left[destination + index] += (seamLeft[index] - left[destination + index]) * gain
            right[destination + index] += (seamRight[index] - right[destination + index]) * gain
        }
    }

    private func reader(for url: URL) -> ClipReader? {
        if let existing = readers[url] { return existing }
        guard let reader = ClipReader(url: url, outputRate: sampleRate, capacity: Self.blockFrames) else {
            return nil
        }
        readers[url] = reader
        return reader
    }
}

/// Reads an audio file as stereo at the output rate, converting the rate
/// when the file has another one. Used by one streamer thread only.
fileprivate final class ClipReader {
    private let file: AVAudioFile
    var channelCount: AVAudioChannelCount { file.processingFormat.channelCount }
    private let outputRate: Double
    private let inputBuffer: AVAudioPCMBuffer
    private let converter: AVAudioConverter?
    private let convertedFormat: AVAudioFormat?
    /// Output frames read ahead of a new position to fill the filter.
    private static let conversionLead: Int64 = 512
    /// Every this many output frames, a position is a whole frame of the file
    /// too (160 for 44.1 → 48 kHz). Nil for odd rates, where it is too far apart.
    private let alignedFrames: Int64?
    /// Output-rate position the converter continues from.
    private var nextConvertedFrame: Int64 = .min
    var lastUsed = 0

    init?(url: URL, outputRate: Double, capacity: Int) {
        guard let file = try? AVAudioFile(forReading: url),
              let inputBuffer = AVAudioPCMBuffer(
                  pcmFormat: file.processingFormat,
                  frameCapacity: AVAudioFrameCount(capacity)
              ) else { return nil }
        self.file = file
        self.outputRate = outputRate
        self.inputBuffer = inputBuffer
        let format = file.processingFormat
        var divisor = Int64(outputRate.rounded())
        var remainder = Int64(format.sampleRate.rounded())
        while remainder != 0 { (divisor, remainder) = (remainder, divisor % remainder) }
        let aligned = Int64(outputRate.rounded()) / max(1, divisor)
        alignedFrames = aligned <= 4096 ? aligned : nil
        if abs(format.sampleRate - outputRate) > 0.5,
           let converted = AVAudioFormat(
               standardFormatWithSampleRate: outputRate,
               channels: format.channelCount
           ),
           let converter = AVAudioConverter(from: format, to: converted) {
            converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
            self.converter = converter
            self.convertedFormat = converted
        } else {
            self.converter = nil
            self.convertedFormat = nil
        }
    }

    /// Fills `count` frames from output-rate position `position` of the
    /// file; returns how many were filled (fewer at the file's end).
    func read(
        from position: Int64,
        count: Int,
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>
    ) -> Int {
        guard position >= 0, count > 0 else { return 0 }
        if converter != nil {
            return readConverted(from: position, count: count, left: left, right: right)
        }
        guard position < file.length else { return 0 }
        let frames = AVAudioFrameCount(min(Int64(count), file.length - position))
        file.framePosition = position
        do {
            try file.read(into: inputBuffer, frameCount: frames)
        } catch {
            return 0
        }
        return copyChannels(of: inputBuffer, left: left, right: right, count: count)
    }

    private func readConverted(
        from position: Int64,
        count: Int,
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>
    ) -> Int {
        guard let converter, let convertedFormat else { return 0 }
        var skipped = 0
        if position != nextConvertedFrame {
            guard sourceFrame(at: position) < file.length else { return 0 }
            // Start earlier and skip to the exact place: at a position that is
            // a whole frame in the file too, so that tracks that start reading
            // at different places stay in phase, and far enough back that the
            // conversion filter has real audio before the first frame used.
            var start = max(0, position - Self.conversionLead)
            if let alignedFrames { start -= start % alignedFrames }
            skipped = Int(position - start)
            file.framePosition = sourceFrame(at: start)
            converter.reset()
        }
        guard let output = AVAudioPCMBuffer(
            pcmFormat: convertedFormat,
            frameCapacity: AVAudioFrameCount(skipped + count)
        ) else {
            nextConvertedFrame = .min
            return 0
        }
        let file = self.file
        let input = inputBuffer
        var reachedEnd = false
        var error: NSError?
        _ = converter.convert(to: output, error: &error) { requested, status in
            if reachedEnd || file.framePosition >= file.length {
                reachedEnd = true
                status.pointee = .endOfStream
                return nil
            }
            let frames = min(requested, input.frameCapacity, AVAudioFrameCount(file.length - file.framePosition))
            do {
                try file.read(into: input, frameCount: frames)
            } catch {
                reachedEnd = true
                status.pointee = .endOfStream
                return nil
            }
            status.pointee = .haveData
            return input
        }
        nextConvertedFrame = position + Int64(output.frameLength) - Int64(skipped)
        if reachedEnd {
            nextConvertedFrame = .min
        }
        return copyChannels(of: output, from: skipped, left: left, right: right, count: count)
    }

    private func sourceFrame(at position: Int64) -> Int64 {
        Int64((Double(position) * file.processingFormat.sampleRate / outputRate).rounded())
    }

    private func copyChannels(
        of buffer: AVAudioPCMBuffer,
        from offset: Int = 0,
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        count: Int
    ) -> Int {
        guard let channels = buffer.floatChannelData else { return 0 }
        let frames = min(count, Int(buffer.frameLength) - offset)
        guard frames > 0 else { return 0 }
        left.update(from: channels[0] + offset, count: frames)
        right.update(from: channels[buffer.format.channelCount > 1 ? 1 : 0] + offset, count: frames)
        return frames
    }
}

/// The background thread that keeps every `TrackRenderer` read ahead. It
/// serves the tracks in turn, a few blocks each, so all of them get their
/// opening ready together when the transport starts.
final class TrackStreamer: @unchecked Sendable {
    static let shared = TrackStreamer()

    private final class Entry {
        weak var renderer: TrackRenderer?
        init(_ renderer: TrackRenderer) { self.renderer = renderer }
    }

    private let lock = NSLock()
    private var entries: [ObjectIdentifier: Entry] = [:]
    private let wakeSignal = DispatchSemaphore(value: 0)

    private init() {
        let thread = Thread { [weak self] in self?.run() }
        thread.name = "MyDAW.TrackStreamer"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func register(_ renderer: TrackRenderer) {
        lock.withLock { entries[ObjectIdentifier(renderer)] = Entry(renderer) }
    }

    func unregister(_ renderer: TrackRenderer) {
        _ = lock.withLock { entries.removeValue(forKey: ObjectIdentifier(renderer)) }
    }

    func wake() {
        wakeSignal.signal()
    }

    private func run() {
        while true {
            let renderers = lock.withLock { entries.values.compactMap(\.renderer) }
            var didWork = false
            for renderer in renderers where renderer.service() {
                didWork = true
            }
            if !didWork {
                _ = wakeSignal.wait(timeout: .now() + .milliseconds(10))
            }
        }
    }
}
