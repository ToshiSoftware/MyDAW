import AVFoundation

@_silgen_name("MyDAWARAOpenDocument")
private func araOpenDocument(
    _ type: UInt32, _ subtype: UInt32, _ manufacturer: UInt32,
    _ open: @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?,
    _ read: @convention(c) (UnsafeMutableRawPointer?, Int64, Int64, UnsafePointer<UnsafeMutablePointer<Float>>) -> Int32,
    _ close: @convention(c) (UnsafeMutableRawPointer?) -> Void
) -> OpaquePointer?
@_silgen_name("MyDAWARACloseDocument") private func araCloseDocument(_ document: OpaquePointer) -> Int32
@_silgen_name("MyDAWARAArchiveID") private func araArchiveID(_ document: OpaquePointer) -> UnsafePointer<CChar>
@_silgen_name("MyDAWARACanRead") private func araCanRead(_ document: OpaquePointer, _ archiveID: UnsafePointer<CChar>) -> Int32
@_silgen_name("MyDAWARAPoll") private func araPoll(_ document: OpaquePointer)
@_silgen_name("MyDAWARAAddSource")
private func araAddSource(
    _ document: OpaquePointer, _ host: UnsafeMutableRawPointer, _ name: UnsafePointer<CChar>, _ objectID: UnsafePointer<CChar>,
    _ frames: Int64, _ sampleRate: Double, _ channels: Int32
) -> OpaquePointer?
@_silgen_name("MyDAWARAIsLicensed") private func araIsLicensed(_ document: OpaquePointer) -> Int32
@_silgen_name("MyDAWARAAbandon") private func araAbandon(_ document: OpaquePointer)
@_silgen_name("MyDAWARAIsBroken") private func araIsBroken(_ document: OpaquePointer) -> Int32
@_silgen_name("MyDAWARAStartAnalysis") private func araStartAnalysis(_ source: OpaquePointer)
@_silgen_name("MyDAWARAAnalysisProgress") private func araAnalysisProgress(_ source: OpaquePointer) -> Double
@_silgen_name("MyDAWARAAddModification")
private func araAddModification(_ source: OpaquePointer, _ name: UnsafePointer<CChar>, _ objectID: UnsafePointer<CChar>) -> OpaquePointer?
@_silgen_name("MyDAWARAObjectID") private func araObjectID(_ modification: OpaquePointer) -> UnsafePointer<CChar>?
@_silgen_name("MyDAWARARemoveModification") private func araRemoveModification(_ modification: OpaquePointer)

private typealias ARAStored = @convention(c) (UnsafeMutableRawPointer?, UnsafeRawPointer?, Int64) -> Void
@_silgen_name("MyDAWARAStoreSource")
private func araStoreSource(_ source: OpaquePointer, _ context: UnsafeMutableRawPointer, _ stored: ARAStored) -> Int32
@_silgen_name("MyDAWARARestoreSource")
private func araRestoreSource(
    _ source: OpaquePointer, _ bytes: UnsafeRawPointer, _ length: Int64, _ archiveID: UnsafePointer<CChar>, _ savedID: UnsafePointer<CChar>
) -> Int32
@_silgen_name("MyDAWARAStoreModification")
private func araStoreModification(_ modification: OpaquePointer, _ context: UnsafeMutableRawPointer, _ stored: ARAStored) -> Int32
@_silgen_name("MyDAWARARestoreModification")
private func araRestoreModification(
    _ modification: OpaquePointer, _ bytes: UnsafeRawPointer, _ length: Int64, _ archiveID: UnsafePointer<CChar>, _ savedID: UnsafePointer<CChar>
) -> Int32

@_silgen_name("MyDAWARAMakeRenderer")
private func araMakeRenderer(_ modification: OpaquePointer, _ start: Double, _ duration: Double) -> OpaquePointer?
@_silgen_name("MyDAWARARender")
private func araRender(
    _ renderer: OpaquePointer, _ frames: Int64, _ context: UnsafeMutableRawPointer,
    _ write: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UnsafePointer<Float>>, Int32) -> Int32
) -> Int32

/// A part of a recording to write with the edits of an ARA plug-in.
struct ARARenderJob {
    let original: URL
    let edit: ClipARAEdit
    /// In seconds.
    let start: Double
    let duration: Double
    let destination: URL
}

enum ARAClipError: LocalizedError {
    case notAvailable(String), notLicensed(String), failed(String), stopped(String), tooManyChannels(URL)

    var errorDescription: String? {
        switch self {
        case .notAvailable(let name): String(localized: "\(name) could not be opened.")
        case .notLicensed(let name): String(localized: "\(name) can't be used on this Mac because its license is not activated.")
        case .stopped(let name): String(localized: "\(name) stopped responding. It is not used again until MyDAW is restarted.")
        case .failed(let name): String(localized: "\(name) could not process the recording.")
        case .tooManyChannels(let url): String(localized: "\(url.lastPathComponent) has more than two channels.")
        }
    }
}

/// A recording as an ARA plug-in reads it, from any thread.
fileprivate final class ARARecording {
    let url: URL
    init(url: URL) { self.url = url }

    final class Reader {
        private let file: AVAudioFile
        private let buffer: AVAudioPCMBuffer

        init?(url: URL) {
            guard let file = try? AVAudioFile(forReading: url),
                  let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_384) else { return nil }
            self.file = file
            self.buffer = buffer
        }

        /// Silence before and after the recording.
        func read(at position: Int64, frames: Int, into channels: UnsafePointer<UnsafeMutablePointer<Float>>) -> Bool {
            let count = Int(file.processingFormat.channelCount)
            for channel in 0..<count { channels[channel].update(repeating: 0, count: frames) }
            var at = max(0, position)
            let end = min(file.length, position + Int64(frames))
            if at < end, file.framePosition != at { file.framePosition = at }
            while at < end {
                guard (try? file.read(into: buffer, frameCount: AVAudioFrameCount(min(Int64(buffer.frameCapacity), end - at)))) != nil,
                      buffer.frameLength > 0, let samples = buffer.floatChannelData else { return false }
                for channel in 0..<count {
                    (channels[channel] + Int(at - position)).update(from: samples[channel], count: Int(buffer.frameLength))
                }
                at += Int64(buffer.frameLength)
            }
            return true
        }
    }
}

/// An ARA plug-in with the recordings it was given. They stay there until
/// the project is closed, so each is analysed once.
@MainActor
final class ARADocument {
    fileprivate struct Source {
        let pointer: OpaquePointer
        let recording: ARARecording
        let objectID: String
        let frames: Int64
        let sampleRate: Double
        let channels: AVAudioChannelCount
        /// Its analysis was restored from a file, or saved to one.
        var isSaved = false
    }

    let plugin: ARAPlugin
    let pointer: OpaquePointer
    let archiveID: String
    fileprivate private(set) var sources: [URL: Source] = [:]
    /// What the plug-in may read, also after an exception left no source.
    private var recordings: [ARARecording] = []
    var isBroken: Bool { araIsBroken(pointer) != 0 }
    /// Asked each time: a license can end or come back while MyDAW runs.
    var isLicensed: Bool { araIsLicensed(pointer) != 0 }

    init(_ plugin: ARAPlugin) throws {
        guard let pointer = araOpenDocument(
            plugin.type, plugin.subtype, plugin.manufacturer,
            { source in
                let recording = Unmanaged<ARARecording>.fromOpaque(source!).takeUnretainedValue()
                return ARARecording.Reader(url: recording.url).map { Unmanaged.passRetained($0).toOpaque() }
            },
            { reader, position, frames, channels in
                let reader = Unmanaged<ARARecording.Reader>.fromOpaque(reader!).takeUnretainedValue()
                return reader.read(at: position, frames: Int(frames), into: channels) ? 1 : 0
            },
            { reader in Unmanaged<ARARecording.Reader>.fromOpaque(reader!).release() }
        ) else { throw ARAClipError.notAvailable(plugin.name) }
        self.plugin = plugin
        self.pointer = pointer
        archiveID = String(cString: araArchiveID(pointer))
    }

    /// Adds the recording if need be and starts its analysis, or takes up
    /// the one saved in `folder`.
    func prepare(_ url: URL, in folder: URL) throws {
        guard sources[url] == nil else { return }
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard format.channelCount <= 2 else { throw ARAClipError.tooManyChannels(url) }
        let recording = ARARecording(url: url)
        recordings.append(recording)
        let objectID = UUID().uuidString
        guard let added = araAddSource(
            pointer, Unmanaged.passUnretained(recording).toOpaque(), url.deletingPathExtension().lastPathComponent, objectID,
            file.length, format.sampleRate, Int32(format.channelCount)) else { throw ARAClipError.failed(plugin.name) }
        var source = Source(
            pointer: added,
            recording: recording, objectID: objectID, frames: file.length, sampleRate: format.sampleRate, channels: format.channelCount)
        if let saved = ARAAnalysisFile.read(ARAAnalysisFile.url(of: url, plugin: plugin, in: folder)),
           saved.frames == file.length, !saved.archive.isEmpty, araCanRead(pointer, saved.archiveID) != 0 {
            source.isSaved = saved.archive.withUnsafeBytes {
                araRestoreSource(source.pointer, $0.baseAddress!, Int64($0.count), saved.archiveID, saved.objectID)
            } != 0
        }
        sources[url] = source
        if araAnalysisProgress(source.pointer) < 1 { araStartAnalysis(source.pointer) }
    }

    func poll() { araPoll(pointer) }

    func progress(of url: URL) -> Double {
        sources[url].map { araAnalysisProgress($0.pointer) } ?? 1
    }

    /// Once the recording is analysed. Without the file it is analysed again
    /// next time.
    func saveAnalysis(of url: URL, in folder: URL) {
        guard let source = sources[url], !source.isSaved,
              let archive = Self.stored({ araStoreSource(source.pointer, $0, $1) }) else { return }
        let file = ARAAnalysisFile(archiveID: archiveID, objectID: source.objectID, frames: source.frames, archive: archive)
        if file.write(to: ARAAnalysisFile.url(of: url, plugin: plugin, in: folder)) { sources[url]?.isSaved = true }
    }

    func canRead(_ edit: ClipARAEdit) -> Bool { araCanRead(pointer, edit.archiveID) != 0 }

    // MARK: Edits shown in the plug-in's window

    func addModification(of url: URL) -> OpaquePointer? {
        sources[url].flatMap { araAddModification($0.pointer, url.lastPathComponent, UUID().uuidString) }
    }

    func remove(_ modification: OpaquePointer) { araRemoveModification(modification) }

    /// The plug-in's present state of a clip. The name it is stored under is
    /// part of it: two clips with the same changes can have different states.
    func edit(of modification: OpaquePointer) -> ClipARAEdit? {
        Self.stored { araStoreModification(modification, $0, $1) }.map {
            ClipARAEdit(plugin: plugin.id, archiveID: archiveID, objectID: araObjectID(modification).map { String(cString: $0) } ?? "", archive: $0)
        }
    }

    func restore(_ edit: ClipARAEdit, to modification: OpaquePointer) {
        edit.archive.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            _ = araRestoreModification(modification, base, Int64(bytes.count), edit.archiveID, edit.objectID)
        }
    }

    /// A renderer for a part of an analysed recording with those edits, for
    /// as long as `body` runs.
    fileprivate func withRenderer<Result>(_ job: ARARenderJob, _ body: (OpaquePointer, Source) throws -> Result) throws -> Result {
        guard let source = sources[job.original],
              let modification = araAddModification(source.pointer, source.recording.url.lastPathComponent, UUID().uuidString) else {
            throw ARAClipError.failed(plugin.name)
        }
        defer { araRemoveModification(modification) }
        let isRestored = job.edit.archive.withUnsafeBytes { bytes in
            bytes.baseAddress.map { araRestoreModification(modification, $0, Int64(bytes.count), job.edit.archiveID, job.edit.objectID) } ?? 0
        }
        guard isRestored != 0, let renderer = araMakeRenderer(modification, job.start, job.duration) else {
            throw ARAClipError.failed(plugin.name)
        }
        return try body(renderer, source)
    }

    private static func stored(_ store: (UnsafeMutableRawPointer, ARAStored) -> Int32) -> Data? {
        final class Box { var data: Data? }
        let box = Box()
        let isDone = withExtendedLifetime(box) {
            store(Unmanaged.passUnretained(box).toOpaque()) { context, bytes, length in
                Unmanaged<Box>.fromOpaque(context!).takeUnretainedValue().data = Data(bytes: bytes!, count: Int(length))
            }
        }
        return isDone != 0 ? box.data : nil
    }

    /// The plug-in hangs in a rendering. Nothing it may still use is freed.
    func abandon() { araAbandon(pointer) }

    /// False when the plug-in failed: this must then be kept.
    func close() -> Bool {
        guard araCloseDocument(pointer) != 0 else { return false }
        sources = [:]
        return true
    }
}

/// What a plug-in found in a recording, in Recordings/ARA: saves analysing it
/// again, and keeps corrections of the detected notes.
private struct ARAAnalysisFile: Codable {
    let archiveID: String
    let objectID: String
    /// Length of the recording.
    let frames: Int64
    let archive: Data

    static func url(of recording: URL, plugin: ARAPlugin, in folder: URL) -> URL {
        folder.appendingPathComponent(recording.deletingPathExtension().lastPathComponent + "." + plugin.id + ".araanalysis")
    }

    static func read(_ url: URL) -> ARAAnalysisFile? {
        (try? Data(contentsOf: url)).flatMap { try? PropertyListDecoder().decode(ARAAnalysisFile.self, from: $0) }
    }

    func write(to url: URL) -> Bool {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(self).write(to: url, options: .atomic)
            return true
        } catch {
            print("Could not save the analysis of a recording: \(error)")
            return false
        }
    }
}

/// Writes recordings with the edits made to them in ARA plug-ins.
@MainActor
enum ARAClipHost {
    private static var documents: [String: ARADocument] = [:]
    /// Not tried again until another project is opened.
    private static var unavailable: Set<String> = []
    /// Those that raised an exception or hung, kept with all they hold, and
    /// their plug-ins, not used again until MyDAW is restarted.
    private static var broken: [ARADocument] = []
    private static func isBroken(_ id: String) -> Bool { broken.contains { $0.plugin.id == id } }

    /// Seconds without progress after which a plug-in is given up.
    static var patience = 60.0
    /// Seconds a cancelled rendering has to end.
    static var cancelPatience = 3.0

    private static func setAsideBroken() {
        for (id, document) in documents where document.isBroken {
            broken.append(document)
            documents[id] = nil
        }
    }

    private static func document(for id: String) throws -> ARADocument {
        setAsideBroken()
        guard isOn else { throw ARAClipError.notAvailable(ARAPlugin.named(id)?.name ?? id) }
        if isBroken(id) { throw ARAClipError.stopped(ARAPlugin.named(id)?.name ?? id) }
        if let document = documents[id] { return document }
        guard !unavailable.contains(id), let plugin = ARAPlugin.named(id) else {
            throw ARAClipError.notAvailable(ARAPlugin.named(id)?.name ?? id)
        }
        do {
            ARAWatchdog.shared.start(watching: plugin.name)
            let document = try ARADocument(plugin)
            documents[id] = document
            return document
        } catch {
            unavailable.insert(id)
            throw error
        }
    }

    /// Whether those edits can be rendered on this Mac. Opens the plug-in
    /// the first time, which takes a moment.
    static func canUse(_ edit: ClipARAEdit) -> Bool {
        guard let document = try? document(for: edit.plugin) else { return false }
        return document.canRead(edit) && document.isLicensed
    }

    /// For the plug-in's window.
    static func editableDocument(for plugin: ARAPlugin) throws -> ARADocument {
        let document = try document(for: plugin.id)
        guard document.isLicensed else { throw ARAClipError.notLicensed(plugin.name) }
        return document
    }

    /// Whether clips are edited with ARA plug-ins at all. When not, none is
    /// opened: edited clips play the sound they have.
    static var isOn: Bool {
        get { UserDefaults.standard.object(forKey: isOnKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: isOnKey)
            if !newValue { closeAll() }
        }
    }
    nonisolated static let isOnKey = "MyDAW.usesARAPlugins"

    /// With the project.
    static func closeAll() {
        ARAClipEditor.shared.close()
        setAsideBroken()
        broken += documents.values.filter { !$0.close() }
        documents = [:]
        unavailable = []
        ARAWatchdog.shared.stop()
    }

    /// The file being written; filled on a background thread.
    private final class Output: @unchecked Sendable {
        let file: AVAudioFile
        let buffer: AVAudioPCMBuffer
        private let lock = NSLock()
        private var written: Int64 = 0
        private var isCancelled = false
        private var result: Bool?
        var error: Error?

        init(_ url: URL, sampleRate: Double, channels: AVAudioChannelCount) throws {
            // Float: edited peaks can pass 0 dB.
            file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ], commonFormat: .pcmFormatFloat32, interleaved: false)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192) else { throw CocoaError(.fileWriteUnknown) }
            self.buffer = buffer
        }

        var frames: Int64 { lock.withLock { written } }
        var isDone: Bool? { lock.withLock { result } }
        func cancel() { lock.withLock { isCancelled = true } }
        func finish(_ isComplete: Bool) { lock.withLock { result = isComplete } }

        func write(_ channels: UnsafePointer<UnsafePointer<Float>>, _ frames: Int) -> Bool {
            guard !lock.withLock({ isCancelled }) else { error = CancellationError(); return false }
            for channel in 0..<Int(buffer.format.channelCount) {
                buffer.floatChannelData![channel].update(from: channels[channel], count: frames)
            }
            buffer.frameLength = AVAudioFrameCount(frames)
            do { try file.write(from: buffer) } catch { self.error = error; return false }
            lock.withLock { written += Int64(frames) }
            return true
        }
    }

    /// Writes the files, one after another. `wait` runs the closure it is
    /// given until that returns true, and throws when the user cancels.
    static func render(_ jobs: [ARARenderJob], wait: (_ progress: () -> Double, _ isDone: () -> Bool) throws -> Void) throws {
        defer { setAsideBroken() }
        for (index, job) in jobs.enumerated() {
            func overall(_ share: Double) -> Double { (Double(index) + share) / Double(jobs.count) }
            let folder = job.destination.deletingLastPathComponent()
            let document = try document(for: job.edit.plugin)
            let name = document.plugin.name
            guard document.canRead(job.edit) else { throw ARAClipError.failed(name) }
            guard document.isLicensed else { throw ARAClipError.notLicensed(name) }
            try document.prepare(job.original, in: folder)
            var analysis = Patience()
            try wait({ overall(0.8 * document.progress(of: job.original)) }) {
                document.poll()
                let progress = document.progress(of: job.original)
                return progress >= 1 || document.isBroken || analysis.isOver(at: progress)
            }
            // One still unfinished may not be used.
            guard !document.isBroken, document.progress(of: job.original) >= 1 else { throw ARAClipError.failed(name) }
            document.saveAnalysis(of: job.original, in: folder)
            try document.withRenderer(job) { renderer, source in
                try write(job, renderer: renderer, source: source, document: document) { output, frames in
                    var rendering = Patience()
                    try wait({ overall(0.8 + 0.2 * Double(output.frames) / Double(frames)) }) {
                        output.isDone != nil || rendering.isOver(at: Double(output.frames))
                    }
                    if output.isDone == nil { throw ARAClipError.stopped(name) }
                }
            }
        }
    }

    /// Runs out when nothing moves for `patience`.
    private struct Patience {
        private var last = -1.0
        private var since = ProcessInfo.processInfo.systemUptime

        @MainActor
        mutating func isOver(at progress: Double) -> Bool {
            let now = ProcessInfo.processInfo.systemUptime
            if progress != last { (last, since) = (progress, now) }
            return now - since > ARAClipHost.patience
        }
    }

    private static func write(
        _ job: ARARenderJob, renderer: OpaquePointer, source: ARADocument.Source, document: ARADocument, wait: (Output, Int64) throws -> Void
    ) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: job.destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let frames = max(1, Int64(saturating: (job.duration * source.sampleRate).rounded()))
        // Named when complete: a file under its final name is a whole one.
        let part = job.destination.deletingPathExtension().appendingPathExtension("part.wav")
        defer { try? manager.removeItem(at: part) }
        do {
            let output = try Output(part, sampleRate: source.sampleRate, channels: source.channels)
            nonisolated(unsafe) let renderer = renderer
            let thread = DispatchQueue.global(qos: .userInitiated)
            thread.async {
                let isComplete = araRender(renderer, frames, Unmanaged.passUnretained(output).toOpaque()) { context, channels, frames in
                    Unmanaged<Output>.fromOpaque(context!).takeUnretainedValue().write(channels, Int(frames)) ? 1 : 0
                }
                output.finish(isComplete != 0)
            }
            do {
                try wait(output, frames)
            } catch {
                // The renderer goes only once its thread has left it.
                output.cancel()
                let end = ProcessInfo.processInfo.systemUptime + cancelPatience
                while output.isDone == nil {
                    guard ProcessInfo.processInfo.systemUptime < end else {
                        document.abandon()
                        throw ARAClipError.stopped(document.plugin.name)
                    }
                    // The thread may itself wait in the plug-in for this one.
                    if !RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005)) { usleep(1000) }
                }
                throw error
            }
            guard output.isDone == true else { throw output.error ?? ARAClipError.failed(document.plugin.name) }
        }
        // What a full disk refused at closing shows only in the length.
        guard try AVAudioFile(forReading: part).length == frames else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: part.path])
        }
        _ = try? manager.removeItem(at: job.destination)
        try manager.moveItem(at: part, to: job.destination)
    }
}
