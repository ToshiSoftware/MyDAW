import CryptoKit
import Foundation

/// The tempo an audio clip was recorded at, and whether it follows the
/// song's, as clips do unless they are taken out: where the two differ it
/// plays a stretched copy of its recording, at the same pitch. The recording
/// itself is never changed.
public struct ClipTempo: Hashable, Sendable {
    /// A stretched copy, in Recordings/Stretched. It can be made again from
    /// what is here, so it may be deleted at any time.
    public struct Rendered: Hashable, Sendable {
        /// The clip's recording.
        public var original: URL
        /// The recordings stretched together, `original` among them: the
        /// microphones of one group keep their phases to each other.
        public var together: [URL]
        /// Length of the recording in seconds.
        public var duration: Double
        /// The song's tempos the copy was made for.
        public var tempos: [TempoPoint]
        /// Ticks from a place in the recording's own tempos to where it is
        /// heard in the song.
        public var offset: Double
    }

    /// The song's tempos when the clip was recorded.
    public var tempos: [TempoPoint]
    /// The time, at those tempos, where the recording's file begins.
    public var origin: Double
    public var follows: Bool
    /// Set while the clip plays a stretched copy.
    public var rendered: Rendered?

    public init(tempos: [TempoPoint], origin: Double, follows: Bool = true, rendered: Rendered? = nil) {
        self.tempos = tempos
        self.origin = origin
        self.follows = follows
        self.rendered = rendered
    }

    /// How the recording is heard in the copy, if it plays one.
    var warp: ClipWarp? {
        rendered.map { ClipWarp(tempo: self, tempos: $0.tempos, offset: $0.offset) }
    }

    /// The place of a time in the file the clip plays, in ticks of the
    /// recording's own tempos.
    func contentTick(atFileTime time: Double) -> Double {
        let recorded = TempoMap(tempos: tempos, meters: [])
        return recorded.ticks(atSeconds: origin + (warp?.recordingTime(atHeard: time) ?? time))
    }
}

/// The curve between times in a recording and times in its stretched copy.
struct ClipWarp: Sendable {
    private let recorded: TempoMap
    private let origin: Double
    private let song: TempoMap
    private let offset: Double
    private let start: Double

    init(tempo: ClipTempo, tempos: [TempoPoint], offset: Double) {
        recorded = TempoMap(tempos: tempo.tempos, meters: [])
        origin = tempo.origin
        song = TempoMap(tempos: tempos, meters: [])
        self.offset = offset
        start = song.seconds(atTick: recorded.ticks(atSeconds: origin) + offset)
    }

    func heardTime(atTick tick: Double) -> Double {
        song.seconds(atTick: tick + offset) - start
    }

    func heardTime(atRecording time: Double) -> Double {
        heardTime(atTick: recorded.ticks(atSeconds: origin + time))
    }

    func recordingTime(atHeard time: Double) -> Double {
        recorded.seconds(atTick: song.ticks(atSeconds: start + time) - offset) - origin
    }

    private static let samples = 256

    /// Whether the recording of that length sounds as it is.
    func isUnchanged(duration: Double) -> Bool {
        if recorded.tempos == song.tempos, recorded.hasOneTempo || abs(offset) < 0.001 { return true }
        return (0...Self.samples).allSatisfy { index in
            let time = duration * Double(index) / Double(Self.samples)
            return abs(heardTime(atRecording: time) - time) < 0.0001
        }
    }

    /// A name for the copy: the same for the same recordings and curve,
    /// wherever in the song it is heard.
    func fileName(original: URL, together: [URL], duration: Double) -> String {
        var text = ([original] + together).map { $0.lastPathComponent.precomposedStringWithCanonicalMapping }.joined(separator: "/")
        for index in 0...Self.samples {
            let time = heardTime(atRecording: duration * Double(index) / Double(Self.samples))
            // In 10 µs, off the round values so that noise does not matter.
            text += "/\(Int64(saturating: (time * 100_000 + 0.37).rounded()))"
        }
        let hash = SHA256.hash(data: Data(text.utf8)).prefix(5).map { String(format: "%02x", $0) }.joined()
        return original.deletingPathExtension().lastPathComponent + "_" + hash + ".wav"
    }
}

/// `ClipTempo` in the project file. Unknown to MyDAW 5.6 and earlier, which
/// play the stretched copy as it is.
public struct ClipTempoDocument: Codable, Hashable {
    struct Rendered: Codable, Hashable {
        let original: String
        let together: [String]?
        let duration: Double
        let tempos: [TempoPoint]
        let offset: Double
    }

    let tempos: [TempoPoint]
    let origin: Double
    /// Only written when false.
    let follows: Bool?
    let rendered: Rendered?

    init(_ tempo: ClipTempo, path: (URL) -> String) {
        tempos = tempo.tempos
        origin = tempo.origin
        follows = tempo.follows ? nil : false
        rendered = tempo.rendered.map {
            Rendered(original: path($0.original), together: $0.together.count > 1 ? $0.together.map(path) : nil,
                     duration: $0.duration, tempos: $0.tempos, offset: $0.offset)
        }
    }

    /// Nil when an edited file makes no sense.
    func tempo(url: (String) -> URL) -> ClipTempo? {
        guard !tempos.isEmpty, origin.isFinite, abs(origin) < 1e7 else { return nil }
        var result = ClipTempo(tempos: tempos, origin: origin, follows: follows ?? true)
        if let rendered {
            let together = rendered.together ?? [rendered.original]
            guard !rendered.tempos.isEmpty, abs(rendered.offset) < Double(MIDITiming.maximumTicks),
                  rendered.duration > 0, rendered.duration < 1e7,
                  together.contains(rendered.original), Set(together).count == together.count else { return nil }
            result.rendered = ClipTempo.Rendered(
                original: url(rendered.original), together: together.map(url),
                duration: rendered.duration, tempos: rendered.tempos, offset: rendered.offset)
        }
        return result
    }

    var recordingPaths: [String] {
        rendered.map { [$0.original] + ($0.together ?? []) } ?? []
    }
}
