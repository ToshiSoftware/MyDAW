import Foundation
import AVFoundation

public final class AudioDiskWriter: @unchecked Sendable {
    public let fileURL: URL
    public let sampleRate: Double
    public let channelCount: AVAudioChannelCount
    public let is24Bit: Bool

    private var audioFile: AVAudioFile?
    private let writeQueue: DispatchQueue
    private var totalFramesWritten: Int64 = 0
    private var isFinalized: Bool = false
    private var framesAtHeaderUpdate: Int64 = 0

    private let failureLock = NSLock()
    private var writeFailed = false
    /// Whether some of the sound could not be written (a full disk, say).
    public var hasFailed: Bool { failureLock.withLock { writeFailed } }

    private func noteFailure(_ reason: String) {
        let isFirst = failureLock.withLock { () -> Bool in
            defer { writeFailed = true }
            return !writeFailed
        }
        if isFirst { print("AudioDiskWriter: \(fileURL.lastPathComponent) is incomplete: \(reason)") }
    }

    public init(
        destinationDirectory: URL,
        trackId: UUID,
        trackName: String,
        sampleRate: Double,
        channelCount: AVAudioChannelCount = 2,
        is24Bit: Bool = true
    ) throws {
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.is24Bit = is24Bit

        // "<track name>_<take number>.wav". The file is created below, so a
        // second writer for a same-named track takes the next number.
        self.fileURL = RecordingFileName.nextURL(in: destinationDirectory, trackName: trackName)

        self.writeQueue = DispatchQueue(
            label: "com.mydaw.diskwriter.\(trackId.uuidString)",
            qos: .userInitiated
        )

        // 24-bit Linear PCM WAV configuration
        let fileSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channelCount,
            AVLinearPCMBitDepthKey: is24Bit ? 24 : 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]

        // Write directly with processing format Float32 non-interleaved
        guard AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: channelCount,
            interleaved: false
        ) != nil else {
            throw NSError(
                domain: "AudioDiskWriter",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to create processing audio format"]
            )
        }

        do {
            self.audioFile = try AVAudioFile(
                forWriting: fileURL,
                settings: fileSettings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
        } catch {
            try? FileManager.default.removeItem(at: fileURL)
            throw error
        }
    }

    /// Asynchronously write incoming PCM buffer to disk to ensure zero audio glitching
    public func write(buffer: AVAudioPCMBuffer) {
        guard !isFinalized, let audioFile = self.audioFile else { return }

        // Make an exact copy of the buffer so audio thread can immediately reuse its buffer
        guard let bufferCopy = buffer.copy() as? AVAudioPCMBuffer else {
            noteFailure("no memory for a buffer")
            return
        }

        writeQueue.async { [weak self] in
            // Nothing after a failure: a gap would move the rest in time.
            guard let self = self, !self.isFinalized, !self.hasFailed else { return }
            do {
                try audioFile.write(from: bufferCopy)
                self.totalFramesWritten += Int64(bufferCopy.frameLength)
            } catch {
                self.noteFailure(error.localizedDescription)
                return
            }
            if Double(self.totalFramesWritten - self.framesAtHeaderUpdate) >= Self.headerUpdateInterval * self.sampleRate {
                self.framesAtHeaderUpdate = self.totalFramesWritten
                self.updateHeader()
            }
        }
    }

    private static let headerUpdateInterval = 5.0

    /// Writes the length so far into the WAV header. AVAudioFile does it only
    /// on closing, so a take cut short by a crash would open as empty.
    private func updateHeader() {
        let file = open(fileURL.path, O_RDWR)
        guard file >= 0 else { return }
        defer { close(file) }
        var header = [UInt8](repeating: 0, count: 8192)
        let count = pread(file, &header, header.count, 0)
        guard count >= 12, header[0..<4].elementsEqual("RIFF".utf8), header[8..<12].elementsEqual("WAVE".utf8) else { return }
        var chunk = 12
        while chunk + 8 <= count {
            let size = (0..<4).reduce(0) { $0 | Int(header[chunk + 4 + $1]) << (8 * $1) }
            if header[chunk..<(chunk + 4)].elementsEqual("data".utf8) {
                let bytesPerFrame = Int(channelCount) * (is24Bit ? 3 : 2)
                let end = Int(lseek(file, 0, SEEK_END))
                let dataSize = max(0, end - chunk - 8) / bytesPerFrame * bytesPerFrame
                guard var data = UInt32(exactly: dataSize)?.littleEndian,
                      var riff = UInt32(exactly: chunk + dataSize)?.littleEndian else { return }
                pwrite(file, &data, 4, off_t(chunk + 4))
                pwrite(file, &riff, 4, 4)
                return
            }
            chunk += 8 + size + size % 2
        }
    }

    /// On `writeQueue`: closes the file, once.
    private func closeFile() {
        guard !isFinalized else { return }
        isFinalized = true
        audioFile = nil // Flushes and closes the file descriptor
        // The last of it is written on closing, without an error to catch.
        let length = (try? AVAudioFile(forReading: fileURL))?.length ?? 0
        if length < totalFramesWritten {
            noteFailure("\(length) of \(totalFramesWritten) frames in the file")
        }
        print("AudioDiskWriter finalized: \(fileURL.lastPathComponent) (\(totalFramesWritten) frames)")
    }

    /// Finalize writing, flush queue, and close file
    public func finalize() async -> URL? {
        await withCheckedContinuation { continuation in
            writeQueue.async {
                self.closeFile()
                continuation.resume(returning: ())
            }
        }
        return self.fileURL
    }

    /// The same without returning before it is done.
    func finalizeNow() {
        writeQueue.sync { closeFile() }
    }
}

/// Names for files MyDAW writes into Recordings: "<name>_<number>.wav" —
/// "Bass_001.wav" for a take, "Reverse_Bass_001.wav" for a reversed clip,
/// "Import_001.wav" for an import. Channel count, rate and bit depth are in
/// the WAV header.
enum RecordingFileName {
    static let maximumNameLength = 40

    /// The track name made safe for a file name: whitespace (half- and
    /// full-width, and "_") becomes a single "_", other symbols and emoji are
    /// dropped, letters of any script are kept, in one Unicode form (NFC),
    /// at most `maximumNameLength` characters. "Track" if nothing is left.
    static func cleanTrackName(_ name: String) -> String {
        var result = ""
        var pendingSeparator = false
        for character in name.precomposedStringWithCanonicalMapping {
            if character.isWhitespace || character == "_" {
                pendingSeparator = !result.isEmpty
                continue
            }
            guard character.isLetter || character.isNumber || character == "-" else { continue }
            if pendingSeparator {
                result.append("_")
                pendingSeparator = false
            }
            result.append(character)
            if result.count >= maximumNameLength { break }
        }
        return result.isEmpty ? "Track" : result
    }

    /// The next free "<track name>_NNN.wav" in `directory`.
    static func nextURL(in directory: URL, trackName: String) -> URL {
        nextURL(in: directory, stem: cleanTrackName(trackName))
    }

    /// The next free "<stem>_NNN.wav" in `directory`: one past the highest
    /// number used there or in its Unused folder, so a file moved away and
    /// back never collides.
    static func nextURL(in directory: URL, stem: String) -> URL {
        let name = stem.precomposedStringWithCanonicalMapping
        let prefix = name + "_"
        var highest = 0
        for folder in [directory, directory.appendingPathComponent("Unused", isDirectory: true)] {
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            for url in files where url.pathExtension.lowercased() == "wav" {
                let stem = url.deletingPathExtension().lastPathComponent.precomposedStringWithCanonicalMapping
                guard stem.hasPrefix(prefix) else { continue }
                let number = stem.dropFirst(prefix.count)
                guard number.count >= 3, number.allSatisfy({ $0.isASCII && $0.isNumber }),
                      let value = Int(number) else { continue }
                highest = max(highest, value)
            }
        }
        // Capped so a file numbered near Int.max cannot overflow.
        var take = min(highest, 999_999) + 1
        var url: URL
        repeat {
            url = directory.appendingPathComponent("\(name)_\(String(format: "%03d", take)).wav")
            take += 1
        } while FileManager.default.fileExists(atPath: url.path)
        return url
    }
}
