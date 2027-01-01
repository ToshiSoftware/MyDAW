import AVFoundation
import AppKit

private typealias StretchPosition = @convention(c) (UnsafeMutableRawPointer?, Double) -> Double
private typealias StretchRead = @convention(c) (UnsafeMutableRawPointer?, Int64, Int32, UnsafePointer<UnsafeMutablePointer<Float>>) -> Int32
private typealias StretchWrite = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UnsafePointer<Float>>, Int32) -> Int32

@_silgen_name("MyDAWStretchRender")
private func stretchRender(
    _ channelCount: Int32, _ sampleRate: Double, _ outputFrames: Int64,
    _ semitones: Double, _ formantBase: Double, _ context: UnsafeMutableRawPointer?,
    _ position: StretchPosition, _ read: StretchRead, _ write: StretchWrite
) -> Int32

/// Converted copies to make in one go: recordings of one length and sample
/// rate along one curve, with one change of pitch.
struct StretchJob: Sendable {
    let originals: [URL]
    let destinations: [URL]
    let warp: ClipWarp
    /// Where the converted part begins in the recordings, and its length, in
    /// seconds. `warp` counts from there.
    var start = 0.0
    let duration: Double
    var pitch: ClipPitch?
}

/// Writes stretched copies on background threads.
final class ClipStretcher: @unchecked Sendable {
    private let jobs: [StretchJob]
    private let group = DispatchGroup()
    private let lock = NSLock()
    private var doneSeconds = 0.0
    private var isCancelled = false
    private var firstError: Error?

    init(_ jobs: [StretchJob]) {
        self.jobs = jobs
    }

    var error: Error? { lock.withLock { firstError } }
    var progress: Double {
        let total = jobs.reduce(0) { $0 + $1.duration }
        return lock.withLock { total > 0 ? min(1, doneSeconds / total) : 1 }
    }
    func cancel() { lock.withLock { isCancelled = true } }
    private var shouldStop: Bool { lock.withLock { isCancelled || firstError != nil } }

    func start() {
        // Some cores are left for the rest of the computer.
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = max(1, min(6, ProcessInfo.processInfo.activeProcessorCount - 2))
        queue.qualityOfService = .userInitiated
        for job in jobs {
            group.enter()
            queue.addOperation { [self] in
                defer { group.leave() }
                do {
                    if shouldStop { throw CancellationError() }
                    try render(job)
                } catch {
                    lock.withLock { firstError = firstError ?? error }
                }
            }
        }
    }

    /// Whether everything was done (or given up) within `seconds`.
    func wait(seconds: Double) -> Bool { group.wait(timeout: .now() + seconds) == .success }

    /// One job while it runs; the C side calls back into it.
    private final class Session {
        let files: [AVAudioFile]
        var outputs: [AVAudioFile] = []
        let sampleRate: Double
        let warp: ClipWarp
        /// Where the converted part begins in the files.
        let firstFrame: Int64
        let readBuffers: [AVAudioPCMBuffer]
        let writeBuffers: [AVAudioPCMBuffer]
        var error: Error?
        let advance: (Int) -> Bool

        init(_ job: StretchJob, partURLs: [URL], advance: @escaping (Int) -> Bool) throws {
            let files = try job.originals.map { try AVAudioFile(forReading: $0) }
            guard let sampleRate = files.first?.processingFormat.sampleRate, files.count == partURLs.count else {
                throw CocoaError(.fileReadCorruptFile)
            }
            self.files = files
            self.sampleRate = sampleRate
            warp = job.warp
            firstFrame = Int64(saturating: (job.start * sampleRate).rounded())
            self.advance = advance
            // Below this a file is written as if at 8000 Hz, and at a few Hz
            // the stretching has no samples to work with.
            guard sampleRate >= 8000, files.allSatisfy({ $0.processingFormat.sampleRate == sampleRate }) else {
                throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: job.originals.first?.path ?? ""])
            }
            readBuffers = try files.map { file in
                guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_384) else { throw CocoaError(.fileReadUnknown) }
                return buffer
            }
            writeBuffers = try files.map { file in
                guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096) else { throw CocoaError(.fileWriteUnknown) }
                return buffer
            }
            // Float: stretched peaks can pass 0 dB.
            for (file, url) in zip(files, partURLs) {
                outputs.append(try AVAudioFile(forWriting: url, settings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: sampleRate,
                    AVNumberOfChannelsKey: file.processingFormat.channelCount,
                    AVLinearPCMBitDepthKey: 32,
                    AVLinearPCMIsFloatKey: true,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false,
                ], commonFormat: .pcmFormatFloat32, interleaved: false))
            }
        }

        func read(_ partStart: Int64, _ frames: Int, _ channels: UnsafePointer<UnsafeMutablePointer<Float>>) throws {
            let start = firstFrame + partStart
            var first = 0
            for (file, buffer) in zip(files, readBuffers) {
                let count = Int(file.processingFormat.channelCount)
                for channel in 0..<count { channels[first + channel].update(repeating: 0, count: frames) }
                var at = max(0, start)
                let end = min(file.length, start + Int64(frames))
                if at < end, file.framePosition != at { file.framePosition = at }
                while at < end {
                    try file.read(into: buffer, frameCount: AVAudioFrameCount(min(Int64(buffer.frameCapacity), end - at)))
                    guard buffer.frameLength > 0, let samples = buffer.floatChannelData else { throw CocoaError(.fileReadCorruptFile) }
                    for channel in 0..<count {
                        (channels[first + channel] + Int(at - start)).update(from: samples[channel], count: Int(buffer.frameLength))
                    }
                    at += Int64(buffer.frameLength)
                }
                first += count
            }
        }

        func write(_ channels: UnsafePointer<UnsafePointer<Float>>, _ frames: Int) throws {
            var first = 0
            for (index, buffer) in writeBuffers.enumerated() {
                let count = Int(buffer.format.channelCount)
                let filled = Int(buffer.frameLength)
                for channel in 0..<count {
                    (buffer.floatChannelData![channel] + filled).update(from: channels[first + channel], count: frames)
                }
                buffer.frameLength += AVAudioFrameCount(frames)
                if Int(buffer.frameLength) + 256 > Int(buffer.frameCapacity) { try flush(index) }
                first += count
            }
        }

        private func flush(_ index: Int) throws {
            guard writeBuffers[index].frameLength > 0 else { return }
            try outputs[index].write(from: writeBuffers[index])
            writeBuffers[index].frameLength = 0
        }

        func finish() throws {
            for index in writeBuffers.indices { try flush(index) }
        }
    }

    private func render(_ job: StretchJob) throws {
        let manager = FileManager.default
        // Named when complete: a file under its final name is a whole one.
        let parts = job.destinations.map { $0.deletingPathExtension().appendingPathExtension("part.wav") }
        defer { parts.forEach { try? manager.removeItem(at: $0) } }
        for url in job.destinations {
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        let length = job.warp.heardTime(atRecording: job.duration)
        guard length.isFinite else { throw CocoaError(.fileReadCorruptFile) }
        var frameCount: Int64 = 0
        do {
            var reported = 0.0
            var written = 0
            var rate = 48000.0
            let session = try Session(job, partURLs: parts) { [self] frames in
                written += frames
                let share = min(1, Double(written) / rate / max(length, 0.001)) * job.duration
                if share - reported > 0.5 {
                    lock.withLock { doneSeconds += share - reported }
                    reported = share
                }
                return !shouldStop
            }
            rate = session.sampleRate
            frameCount = max(1, Int64(saturating: (length * session.sampleRate).rounded(.up)))
            try checkSpace(for: session.files, frameCount: frameCount, in: job.destinations)
            let semitones = job.pitch.map { Double($0.cents) / 100 } ?? 0
            var formantBase = 0.0
            if job.pitch?.keepsFormants == true {
                formantBase = try BasePitch.find(in: session.files, start: job.start, duration: job.duration) ?? BasePitch.fallback
            }
            let channels = session.files.reduce(0) { $0 + Int($1.processingFormat.channelCount) }
            let context = Unmanaged.passUnretained(session).toOpaque()
            let done = withExtendedLifetime(session) {
                stretchRender(
                    Int32(channels), session.sampleRate, frameCount, semitones, formantBase, context,
                    { context, frame in
                        let session = Unmanaged<Session>.fromOpaque(context!).takeUnretainedValue()
                        return session.warp.recordingTime(atHeard: frame / session.sampleRate) * session.sampleRate
                    },
                    { context, start, frames, channels in
                        let session = Unmanaged<Session>.fromOpaque(context!).takeUnretainedValue()
                        do { try session.read(start, Int(frames), channels) } catch { session.error = error; return 0 }
                        return 1
                    },
                    { context, channels, frames in
                        let session = Unmanaged<Session>.fromOpaque(context!).takeUnretainedValue()
                        do { try session.write(channels, Int(frames)) } catch { session.error = error; return 0 }
                        return session.advance(Int(frames)) ? 1 : 0
                    })
            }
            guard done == 1 else { throw session.error ?? CancellationError() }
            try session.finish()
            lock.withLock { doneSeconds += job.duration - reported }
        }
        // What a full disk refused at closing shows only in the length.
        for part in parts {
            guard try AVAudioFile(forReading: part).length == frameCount else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: part.path])
            }
        }
        for (part, destination) in zip(parts, job.destinations) {
            _ = try? manager.removeItem(at: destination)
            try manager.moveItem(at: part, to: destination)
        }
    }
}

private extension ClipStretcher {
    /// Before writing: a copy that cannot be finished would only fill the disk.
    func checkSpace(for files: [AVAudioFile], frameCount: Int64, in destinations: [URL]) throws {
        let frameBytes = files.map { 4 * Int64($0.processingFormat.channelCount) }
        // A WAV file holds 4 GB.
        guard frameBytes.allSatisfy({ frameCount < Int64(UInt32.max - 65_536) / $0 }) else {
            throw NSError(domain: "MyDAW.Audio", code: 1, userInfo: [
                NSLocalizedDescriptionKey: String(localized: "A recording is too long for one audio file (4 GB) at this tempo.")
            ])
        }
        guard let folder = destinations.first?.deletingLastPathComponent(),
              let free = try? FileManager.default.attributesOfFileSystem(forPath: folder.path)[.systemFreeSize] as? Int64 else { return }
        guard frameBytes.reduce(0, +) * frameCount < free else {
            throw CocoaError(.fileWriteOutOfSpace, userInfo: [NSFilePathErrorKey: folder.path])
        }
    }
}

extension ClipStretcher {
    /// While `run` waits, its progress window handles events in the middle of
    /// an edit: nothing may save, change or replace the project then.
    @MainActor static private(set) var isRunning = false
    @MainActor private static var waiting: [() -> Void] = []

    /// Runs `action` now, or once the edit that waits for the copies is done.
    @MainActor
    static func whenIdle(_ action: @escaping () -> Void) {
        if isRunning { waiting.append(action) } else { action() }
    }

    @MainActor
    private static func finishRunning() {
        isRunning = false
        guard !waiting.isEmpty else { return }
        let actions = waiting
        waiting = []
        // The default mode comes round only after the edit, and not while
        // another window like this one is up.
        RunLoop.main.perform(inModes: [.default]) {
            MainActor.assumeIsolated { actions.forEach { whenIdle($0) } }
        }
    }

    /// Makes the copies, with a progress window when it takes longer than a
    /// moment. Throws `CancellationError` when cancelled there. The sound
    /// edited in ARA plug-ins (`ara`) is written first: it may be what is
    /// converted.
    @MainActor
    static func run(_ jobs: [StretchJob], ara: [ARARenderJob] = []) throws {
        guard !jobs.isEmpty || !ara.isEmpty else { return }
        // Not from within the wait for another edit: that one goes on, and
        // this one is taken back as if cancelled.
        guard !isRunning else { throw CancellationError() }
        isRunning = true
        defer { finishRunning() }
        try ARAClipHost.render(ara) { progress, isDone in
            var isCancelled = false
            wait(progress: progress, cancel: { isCancelled = true }) { seconds in
                let end = Date(timeIntervalSinceNow: seconds)
                while !isCancelled, !isDone() {
                    guard Date() < end else { return false }
                    usleep(2000)
                }
                return true
            }
            if isCancelled { throw CancellationError() }
        }
        guard !jobs.isEmpty else { return }
        let stretcher = ClipStretcher(jobs)
        stretcher.start()
        wait(progress: { stretcher.progress }, cancel: { stretcher.cancel() }) { stretcher.wait(seconds: $0) }
        if let error = stretcher.error { throw error }
    }

    /// Waits until `isDone`, which takes up to the seconds it is given, with
    /// a progress window when it takes longer than a moment.
    @MainActor
    private static func wait(progress: () -> Double, cancel: @escaping () -> Void, isDone: (Double) -> Bool) {
        if !isDone(0.5) {
            let window = StretchProgressWindow(onCancel: cancel)
            // A session of its own rather than runModal: this can run inside
            // a main-queue task (a control command), where nothing else on
            // that queue, so no call to end the modal loop, gets its turn.
            let session = NSApp.beginModalSession(for: window.panel)
            while !isDone(0.02) {
                window.bar.doubleValue = progress()
                _ = NSApp.runModalSession(session)
                RunLoop.current.run(mode: .modalPanel, before: Date())
            }
            NSApp.endModalSession(session)
            window.panel.orderOut(nil)
        }
    }
}

@MainActor
private final class StretchProgressWindow: NSObject {
    let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 110), styleMask: [.titled], backing: .buffered, defer: false)
    let bar = NSProgressIndicator()
    private let onCancel: () -> Void

    init(onCancel: @escaping () -> Void) {
        self.onCancel = onCancel
        super.init()
        panel.title = String(localized: "Convert Recordings")
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = 1
        let label = NSTextField(labelWithString: String(localized: "Converting recordings…"))
        let button = NSButton(title: String(localized: "Cancel"), target: self, action: #selector(cancel))
        button.keyEquivalent = "\u{1b}"
        let stack = NSStackView(views: [label, bar, button])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView = stack
        bar.widthAnchor.constraint(equalToConstant: 340).isActive = true
        button.trailingAnchor.constraint(equalTo: bar.trailingAnchor).isActive = true
        panel.center()
        // Above the Change Pitch window.
        panel.level = .modalPanel
    }

    @objc private func cancel() { onCancel() }
}
