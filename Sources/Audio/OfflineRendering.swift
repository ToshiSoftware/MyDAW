import AVFoundation
import AudioToolbox

@_silgen_name("MyDAWAtomicLoad64")
private func atomicLoad(_ pointer: UnsafePointer<Int64>) -> Int64

@_silgen_name("MyDAWAtomicStore64")
private func atomicStore(_ pointer: UnsafeMutablePointer<Int64>, _ value: Int64)

/// The host time of the render cycle under way, for units whose timestamp
/// carries none. During an offline render AVAudioEngine marks no timestamp's
/// host time valid and the cycles come much faster than the clock, so the
/// render sets the time each cycle would have been heard at; the renderers,
/// the MIDI feeders and the automation then keep their one way of finding
/// their place. Otherwise it is the machine's clock.
enum RenderHostClock {
    private static let offlineTime: UnsafeMutablePointer<Int64> = {
        let pointer = UnsafeMutablePointer<Int64>.allocate(capacity: 1)
        pointer.initialize(to: 0)
        return pointer
    }()

    static func now() -> UInt64 {
        let offline = atomicLoad(offlineTime)
        return offline == 0 ? mach_absolute_time() : UInt64(bitPattern: offline)
    }

    /// Nil: back to the machine's clock.
    static func setOfflineTime(_ hostTime: UInt64?) {
        atomicStore(offlineTime, hostTime.map { Int64(bitPattern: $0) } ?? 0)
    }
}

/// Renders the master output of an engine in offline manual rendering mode
/// into a file, on a thread of its own, as fast as the plug-ins and the disk
/// allow. The engine is started and the transport anchored before `start()`.
final class OfflineMasterRender: @unchecked Sendable {
    static let framesPerCycle: AVAudioFrameCount = 512
    static let maximumFrames: AVAudioFrameCount = 4096
    /// How long the disk may take to deliver the next blocks.
    private static let readTimeout: TimeInterval = 30.0

    private let engine: AVAudioEngine
    private let file: AVAudioFile
    private let renderers: [TrackRenderer]
    private let sampleRate: Double
    private let baseHostTime: UInt64
    /// Frames rendered before the file begins, and frames in the file.
    private let skipFrames: Int64
    private let frameCount: Int64

    private let finished = DispatchGroup()
    private let lock = NSLock()
    private var isCancelled = false
    private var isDone = false
    private var written: Int64 = 0
    private var failure: Error?
    private var cycleStart: TimeInterval?

    init(
        engine: AVAudioEngine, file: AVAudioFile, renderers: [TrackRenderer], sampleRate: Double,
        baseHostTime: UInt64, skipFrames: Int64, frameCount: Int64
    ) {
        self.engine = engine
        self.file = file
        self.renderers = renderers
        self.sampleRate = sampleRate
        self.baseHostTime = baseHostTime
        self.skipFrames = skipFrames
        self.frameCount = frameCount
    }

    /// Frames in the file so far, whether the thread has ended, and why if
    /// it failed.
    var status: (written: Int64, isDone: Bool, failure: Error?) {
        lock.withLock { (written, isDone, failure) }
    }

    /// How long the cycle under way has taken: milliseconds as a rule, longer
    /// when a plug-in waits for something in it, or hangs.
    var cycleAge: TimeInterval {
        lock.withLock { cycleStart.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0 }
    }

    /// The file is of no use any more, its thread hanging until MyDAW ends.
    func removeFile() { try? FileManager.default.removeItem(at: file.url) }

    func start() {
        finished.enter()
        let thread = Thread { [self] in
            var failure: Error?
            do {
                try run()
            } catch {
                failure = error
            }
            lock.withLock {
                self.failure = failure
                isDone = true
            }
            finished.leave()
        }
        thread.name = "MyDAW.OfflineRender"
        thread.qualityOfService = .userInitiated
        // Plug-ins may count on as much stack as Core Audio's threads have.
        thread.stackSize = 8 << 20
        thread.start()
    }

    func cancel() { lock.withLock { isCancelled = true } }

    /// Ends the render; once true is returned its thread no longer touches
    /// the engine. False when it has not ended after `seconds`: a plug-in
    /// hangs in there, and the engine's lock is held until it returns.
    /// The main thread goes on meanwhile: offline, an instrument may wait in
    /// its render for something done there (a singing instrument for its voice).
    @MainActor func cancelAndWait(atMost seconds: Double) async -> Bool {
        cancel()
        return await withCheckedContinuation { continuation in
            // Both blocks run on the main queue.
            nonisolated(unsafe) var isAnswered = false
            let answer = { (hasEnded: Bool) in
                guard !isAnswered else { return }
                isAnswered = true
                continuation.resume(returning: hasEnded)
            }
            finished.notify(queue: .main) { answer(true) }
            if seconds < .infinity {
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { answer(false) }
            }
        }
    }

    /// The same for a caller on the main thread that cannot be suspended.
    /// False when the render has not ended after `seconds`.
    func cancelAndWaitRunningMainLoop(atMost seconds: Double) -> Bool {
        cancel()
        let end = ProcessInfo.processInfo.systemUptime + seconds
        while finished.wait(timeout: .now()) == .timedOut {
            guard ProcessInfo.processInfo.systemUptime < end else { return false }
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        return true
    }

    private var cancelled: Bool { lock.withLock { isCancelled } }

    private func run() throws {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: Self.maximumFrames),
              let slice = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: Self.maximumFrames) else {
            throw Self.error(String(localized: "Could not prepare the master output."))
        }
        let ticksPerFrame = Double(AudioConvertNanosToHostTime(1_000_000_000)) / sampleRate
        let total = skipFrames + frameCount
        var position: Int64 = 0
        while position < total {
            if cancelled { throw CancellationError() }
            try waitForAudio()
            RenderHostClock.setOfflineTime(baseHostTime + UInt64((Double(position) * ticksPerFrame).rounded()))
            // An edit in MyDAW can restart the engine under the render.
            guard engine.isRunning, engine.isInManualRenderingMode,
                  engine.manualRenderingSampleTime == position else { throw MasterExportInterrupted() }
            let frames = AVAudioFrameCount(min(Int64(Self.framesPerCycle), total - position))
            var result: Result<AVAudioEngineManualRenderingStatus, Error> = .success(.error)
            let engine = self.engine
            lock.withLock { cycleStart = ProcessInfo.processInfo.systemUptime }
            let raised = ObjCExceptionCatcher.run {
                result = Result { try engine.renderOffline(frames, to: buffer) }
            }
            lock.withLock { cycleStart = nil }
            if let raised { throw Self.error(raised) }
            switch try result.get() {
            case .success:
                break
            case .cannotDoInCurrentContext:
                // The engine is busy with a change; the same cycle again.
                Thread.sleep(forTimeInterval: 0.001)
                continue
            default:
                throw Self.error(String(localized: "The audio engine could not render the mix."))
            }
            guard buffer.frameLength == frames else {
                throw Self.error(String(localized: "The audio engine could not render the mix."))
            }
            let first = Int(max(0, skipFrames - position))
            position += Int64(frames)
            guard first < Int(frames) else { continue }
            let count = Int(frames) - first
            if first == 0 {
                try file.write(from: buffer)
            } else if let source = buffer.floatChannelData, let destination = slice.floatChannelData {
                for channel in 0..<Int(buffer.format.channelCount) {
                    destination[channel].update(from: source[channel] + first, count: count)
                }
                slice.frameLength = AVAudioFrameCount(count)
                try file.write(from: slice)
            }
            lock.withLock { written += Int64(count) }
        }
    }

    /// The render outruns the disk: waits until every track has the next
    /// cycle read ahead (in real time a late block is silence).
    private func waitForAudio() throws {
        let frames = Int64(Self.maximumFrames)
        var deadline: Date?
        for renderer in renderers {
            while !renderer.hasAudioAhead(frames: frames) {
                if cancelled { throw CancellationError() }
                let limit = deadline ?? Date().addingTimeInterval(Self.readTimeout)
                deadline = limit
                guard Date() < limit else {
                    throw Self.error(String(localized: "The audio files could not be read in time."))
                }
                TrackStreamer.shared.wake()
                Thread.sleep(forTimeInterval: 0.0005)
            }
        }
    }

    private static func error(_ text: String) -> NSError {
        NSError(domain: "MyDAW.Export", code: 5, userInfo: [NSLocalizedDescriptionKey: text])
    }
}
