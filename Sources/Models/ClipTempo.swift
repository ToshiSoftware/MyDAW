import CryptoKit
import Foundation

/// A change of an audio clip's pitch, its length staying the same.
public struct ClipPitch: Hashable, Sendable, Codable {
    public static let centsRange = -1200...1200

    /// Never 0 in a clip: that is no `ClipPitch`.
    public let cents: Int
    /// Whether a voice keeps its character.
    public let keepsFormants: Bool

    /// Nil for no change.
    public init?(cents: Int, keepsFormants: Bool) {
        guard cents != 0 else { return nil }
        self.init(clamping: Double(cents), keepsFormants: keepsFormants)
    }

    private init(clamping cents: Double, keepsFormants: Bool) {
        let range = Self.centsRange
        self.cents = cents.isFinite ? Int(min(Double(range.upperBound), max(Double(range.lowerBound), cents)).rounded()) : 0
        self.keepsFormants = keepsFormants
    }

    /// 0 cents when an edited file makes no sense; `ClipTempoDocument` drops it.
    public init(from decoder: Decoder) {
        let values = try? decoder.container(keyedBy: CodingKeys.self)
        self.init(clamping: (try? values?.decode(Double.self, forKey: .cents)) ?? 0,
                  keepsFormants: (try? values?.decode(Bool.self, forKey: .keepsFormants)) ?? false)
    }
}

/// The tempo an audio clip was recorded at, whether it follows the song's, as
/// clips do unless they are taken out, and a change of its pitch. Where the
/// tempos differ or the pitch is changed it plays a converted copy of its
/// recording. The recording itself is never changed.
public struct ClipTempo: Hashable, Sendable {
    /// A converted copy, in Recordings/Stretched. It can be made again from
    /// what is here, so it may be deleted at any time.
    public struct Rendered: Hashable, Sendable {
        /// The clip's recording.
        public var original: URL
        /// The recordings converted together, `original` among them: the
        /// microphones of one group keep their phases to each other.
        public var together: [URL]
        /// Where the converted part begins in the recording, in seconds; nil
        /// when all of it was converted, as without a change of pitch.
        public var start: Double?
        /// Length of what was converted, in seconds.
        public var duration: Double
        public var pitch: ClipPitch?
        /// The song's tempos the copy was made for; the recording's own when
        /// only the pitch is changed.
        public var tempos: [TempoPoint]
        /// Ticks from a place in the recording's own tempos to where it is
        /// heard in the song.
        public var offset: Double
        /// The edits in an ARA plug-in it was made with.
        public var ara: EditedSound?
    }

    /// A file in Recordings/ARA with the plug-in's edits of the part from
    /// `Rendered.start` on, before any stretching or change of pitch.
    public struct EditedSound: Hashable, Sendable {
        public var editID: String
        public var file: URL
    }

    /// The song's tempos when the clip was recorded.
    public var tempos: [TempoPoint]
    /// The time, at those tempos, where the recording's file begins.
    public var origin: Double
    public var follows: Bool
    public var pitch: ClipPitch?
    /// What was changed with an ARA plug-in such as Melodyne.
    public var ara: ClipARAEdit?
    /// Set while the clip plays a converted copy.
    public var rendered: Rendered?

    public init(tempos: [TempoPoint], origin: Double, follows: Bool = true, pitch: ClipPitch? = nil, ara: ClipARAEdit? = nil, rendered: Rendered? = nil) {
        self.tempos = tempos
        self.origin = origin
        self.follows = follows
        self.pitch = pitch
        self.ara = ara
        self.rendered = rendered
    }

    /// Whether the clip is heard at another tempo than it was recorded at.
    var isStretched: Bool {
        rendered.map { $0.tempos != tempos || $0.offset != 0 } ?? false
    }

    /// How the recording is heard in the copy, if it plays one.
    var warp: ClipWarp? {
        rendered.map { ClipWarp(tempo: self, tempos: $0.tempos, offset: $0.offset, start: $0.start ?? 0) }
    }

    /// The place of a time in the file the clip plays, in ticks of the
    /// recording's own tempos.
    func contentTick(atFileTime time: Double) -> Double {
        let recorded = TempoMap(tempos: tempos, meters: [])
        return recorded.ticks(atSeconds: origin + (rendered?.start ?? 0) + (warp?.recordingTime(atHeard: time) ?? time))
    }
}

/// The curve between times in a recording, or in the part of it from `start`
/// on, and times in its converted copy.
struct ClipWarp: Sendable {
    private let recorded: TempoMap
    private let origin: Double
    private let song: TempoMap
    private let offset: Double
    private let start: Double

    init(tempo: ClipTempo, tempos: [TempoPoint], offset: Double, start partStart: Double = 0) {
        recorded = TempoMap(tempos: tempo.tempos, meters: [])
        origin = tempo.origin + partStart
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
    func fileName(original: URL, together: [URL], start: Double?, duration: Double, pitch: ClipPitch?, araEditID: String? = nil) -> String {
        var text = ([original] + together).map { $0.lastPathComponent.precomposedStringWithCanonicalMapping }.joined(separator: "/")
        for index in 0...Self.samples {
            let time = heardTime(atRecording: duration * Double(index) / Double(Self.samples))
            // In 10 µs, off the round values so that noise does not matter.
            text += "/\(Int64(saturating: (time * 100_000 + 0.37).rounded()))"
        }
        // Copies without these keep the names they had in MyDAW 6.0.
        if let pitch { text += "/pitch \(pitch.cents)\(pitch.keepsFormants ? "F" : "")" }
        if let start { text += "/from \(Int64(saturating: (start * 1000).rounded()))" }
        if let araEditID { text += "/ara \(araEditID)" }
        let hash = SHA256.hash(data: Data(text.utf8)).prefix(5).map { String(format: "%02x", $0) }.joined()
        return original.deletingPathExtension().lastPathComponent + "_" + hash + ".wav"
    }
}

/// `ClipTempo` in the project file. Unknown to MyDAW 5.6 and earlier, which
/// play the converted copy as it is; 6.0 does not know `pitch` and `start`, 6.1 `ara`.
public struct ClipTempoDocument: Codable, Hashable {
    struct Rendered: Codable, Hashable {
        let original: String
        let together: [String]?
        let start: Double?
        let duration: Double
        let pitch: ClipPitch?
        let tempos: [TempoPoint]
        let offset: Double
        let ara: String?
        let araFile: String?
    }

    let tempos: [TempoPoint]
    let origin: Double
    /// Only written when false.
    let follows: Bool?
    let pitch: ClipPitch?
    /// ID of a `ClipARAEditDocument` in the project file.
    let ara: String?
    let rendered: Rendered?

    init(_ tempo: ClipTempo, path: (URL) -> String) {
        tempos = tempo.tempos
        origin = tempo.origin
        follows = tempo.follows ? nil : false
        pitch = tempo.pitch
        ara = tempo.ara?.id
        rendered = tempo.rendered.map {
            Rendered(original: path($0.original), together: $0.together.count > 1 ? $0.together.map(path) : nil,
                     start: $0.start, duration: $0.duration, pitch: $0.pitch, tempos: $0.tempos, offset: $0.offset,
                     ara: $0.ara?.editID, araFile: $0.ara.map { path($0.file) })
        }
    }

    /// Nil when an edited file makes no sense.
    func tempo(araEdits: [String: ClipARAEdit], url: (String) -> URL) -> ClipTempo? {
        guard !tempos.isEmpty, origin.isFinite, abs(origin) < 1e7 else { return nil }
        var result = ClipTempo(tempos: tempos, origin: origin, follows: follows ?? true, pitch: Self.known(pitch), ara: ara.flatMap { araEdits[$0] })
        if let rendered {
            let together = rendered.together ?? [rendered.original]
            guard !rendered.tempos.isEmpty, abs(rendered.offset) < Double(MIDITiming.maximumTicks),
                  rendered.duration > 0, rendered.duration < 1e7,
                  (0..<1e7).contains(rendered.start ?? 0),
                  together.contains(rendered.original), Set(together).count == together.count else { return nil }
            result.rendered = ClipTempo.Rendered(
                original: url(rendered.original), together: together.map(url),
                start: rendered.start, duration: rendered.duration, pitch: Self.known(rendered.pitch), tempos: rendered.tempos, offset: rendered.offset,
                ara: rendered.ara.flatMap { id in rendered.araFile.map { ClipTempo.EditedSound(editID: id, file: url($0)) } })
        }
        return result
    }

    private static func known(_ pitch: ClipPitch?) -> ClipPitch? {
        pitch?.cents == 0 ? nil : pitch
    }

    var recordingPaths: [String] {
        rendered.map { [$0.original] + ($0.together ?? []) + [$0.araFile].compactMap { $0 } } ?? []
    }
}
