import Foundation

/// One blue dot on a track's volume automation line. `level` is the dot's
/// height (see `VolumeAutomationScale`), so the file never has to hold an
/// infinite number of decibels. `curve` bends the line from this dot to the
/// next: 0 straight, up to +1 bulging upwards, down to -1 downwards.
public struct VolumeAutomationPoint: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var time: Double
    public var level: Double
    public var curve: Double

    public init(id: UUID = UUID(), time: Double, level: Double, curve: Double = 0) {
        self.id = id
        self.time = time
        self.level = level
        self.curve = curve
    }

    private enum CodingKeys: String, CodingKey { case id, time, level, curve }

    /// Files from before curves have none: straight lines.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        time = ProjectFileLimits.seconds(try values.decode(Double.self, forKey: .time))
        level = try values.decode(Double.self, forKey: .level)
        curve = VolumeAutomationScale.clampedCurve(try values.decodeIfPresent(Double.self, forKey: .curve) ?? 0)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(time, forKey: .time)
        try values.encode(level, forKey: .level)
        if curve != 0 { try values.encode(curve, forKey: .curve) }
    }
}

/// What has a volume automation line: a track, or the master.
@MainActor
public protocol VolumeAutomationOwner: ObservableObject {
    var isVolumeAutomationEnabled: Bool { get set }
    var volumeAutomation: [VolumeAutomationPoint] { get set }
}

extension AudioTrack: VolumeAutomationOwner {}

/// The master's line (see `AudioEngineManager.masterAutomation`).
@MainActor
public final class MasterVolumeAutomation: ObservableObject, VolumeAutomationOwner {
    @Published public var isVolumeAutomationEnabled = false
    @Published public var volumeAutomation: [VolumeAutomationPoint] = []

    public init() {}
}

/// The automation lane's vertical scale. Level 1 is the top of the lane
/// (+12 dB) and level 0 its bottom (-∞). Decibels are linear from +12 down to
/// -60 dB; the short band below that fades to silence. Dots are joined
/// straight in level, so what the line shows is what is heard.
public enum VolumeAutomationScale {
    public static let maximumDB = 12.0
    private static let floorDB = -60.0
    private static let silenceBand = 0.06
    private static let floorGain = 0.001 // -60 dB
    /// Numeric entries at or below this mean silence.
    private static let silenceDB = -120.0

    public static let unityLevel = level(forDB: 0.0)

    public static func clamped(_ level: Double) -> Double {
        min(1.0, max(0.0, level))
    }

    public static func gain(forLevel level: Double) -> Double {
        let level = clamped(level)
        guard level >= silenceBand else { return floorGain * level / silenceBand }
        let fraction = (level - silenceBand) / (1.0 - silenceBand)
        return pow(10.0, (floorDB + fraction * (maximumDB - floorDB)) / 20.0)
    }

    public static func level(forDB db: Double) -> Double {
        guard db > silenceDB else { return 0.0 }
        if db < floorDB {
            return silenceBand * pow(10.0, db / 20.0) / floorGain
        }
        let fraction = (min(db, maximumDB) - floorDB) / (maximumDB - floorDB)
        return silenceBand + fraction * (1.0 - silenceBand)
    }

    /// "+3.2 dB", "0.0 dB", "-∞ dB".
    public static func text(forLevel level: Double) -> String {
        guard clamped(level) > 0.0 else { return "-∞ dB" }
        let db = 20.0 * log10(gain(forLevel: level))
        let rounded = (db * 10.0).rounded() / 10.0
        return String(format: rounded > 0 ? "+%.1f dB" : "%.1f dB", rounded == 0 ? 0.0 : rounded)
    }

    /// The field's text as a level; nil when it is no value within the range.
    /// "-inf" and "-∞" mean silence.
    public static func level(parsing text: String) -> Double? {
        let cleaned = text.lowercased()
            .replacingOccurrences(of: "db", with: "")
            .replacingOccurrences(of: ",", with: ".")
            .trimmingCharacters(in: .whitespaces)
        if ["-inf", "-∞", "inf", "∞"].contains(cleaned) { return 0.0 }
        guard let db = Double(cleaned), db.isFinite, db <= maximumDB else { return nil }
        return level(forDB: db)
    }

    /// The line's height at `time`: level held before the first dot and after
    /// the last. Without dots the line lies at 0 dB. Also used on the render
    /// thread: it neither allocates nor locks.
    public static func level(at time: Double, in points: UnsafeBufferPointer<VolumeAutomationPoint>) -> Double {
        guard let first = points.first, let last = points.last else { return unityLevel }
        if time <= first.time { return first.level }
        if time >= last.time { return last.level }
        var low = 0
        var high = points.count - 1
        while high - low > 1 {
            let middle = (low + high) / 2
            if points[middle].time <= time {
                low = middle
            } else {
                high = middle
            }
        }
        let span = points[high].time - points[low].time
        guard span > 0.0 else { return points[high].level }
        return segmentLevel(from: points[low], to: points[high], fraction: (time - points[low].time) / span)
    }

    /// `offset` limited so that no dot of `ids` passes the start of the song
    /// or a neighbour that stays where it is, on any of `lines`.
    public static func groupTimeOffset(
        _ offset: Double, moving ids: Set<UUID>, in lines: [[VolumeAutomationPoint]], spacing: Double
    ) -> Double {
        var earliest = -Double.infinity
        var latest = Double.infinity
        for points in lines {
            for (index, point) in points.enumerated() where ids.contains(point.id) {
                if index == 0 {
                    earliest = max(earliest, -point.time)
                } else if !ids.contains(points[index - 1].id) {
                    earliest = max(earliest, points[index - 1].time + spacing - point.time)
                }
                if index + 1 < points.count, !ids.contains(points[index + 1].id) {
                    latest = min(latest, points[index + 1].time - spacing - point.time)
                }
            }
        }
        // Dots already closer than `spacing` must not be pushed apart.
        return min(max(0, latest), max(min(0, earliest), offset))
    }

    /// New dots like those of `ids` in `points`. A curve is kept only where
    /// the dot it leads to is copied too.
    static func copies(of ids: Set<UUID>, in points: [VolumeAutomationPoint]) -> [VolumeAutomationPoint] {
        points.indices.filter { ids.contains(points[$0].id) }.map { index in
            let leadsToCopy = index + 1 < points.count && ids.contains(points[index + 1].id)
            return VolumeAutomationPoint(
                time: points[index].time, level: points[index].level, curve: leadsToCopy ? points[index].curve : 0)
        }
    }

    /// `points` with `copies` (in time order) in place of the dots in the
    /// time they cover.
    static func line(
        _ points: [VolumeAutomationPoint], replacedBy copies: [VolumeAutomationPoint], spacing: Double
    ) -> [VolumeAutomationPoint] {
        guard let start = copies.first?.time, let end = copies.last?.time else { return points }
        return points.filter { $0.time <= start - spacing } + copies + points.filter { $0.time >= end + spacing }
    }

    // MARK: Curves

    /// How far a curve of 1 bends: the exponent of the segment's shape.
    private static let maximumBend = 6.0

    public static func clampedCurve(_ curve: Double) -> Double {
        guard curve.isFinite else { return 0 }
        return min(1.0, max(-1.0, curve))
    }

    /// The level `fraction` (0…1) of the way from `start` to `end`, along
    /// `start`'s curve: an exponential segment, so a positive curve bulges
    /// upwards whether the line rises or falls.
    public static func segmentLevel(from start: VolumeAutomationPoint, to end: VolumeAutomationPoint, fraction: Double) -> Double {
        let rise = end.level - start.level
        let bend = shapeExponent(curve: start.curve, rise: rise)
        guard abs(bend) > 1e-6 else { return start.level + rise * fraction }
        return start.level + rise * (exp(bend * fraction) - 1.0) / (exp(bend) - 1.0)
    }

    /// Negative exponents rise early (bulge up on a rising line).
    private static func shapeExponent(curve: Double, rise: Double) -> Double {
        guard curve != 0, rise != 0 else { return 0 }
        return (rise > 0 ? -1.0 : 1.0) * maximumBend * clampedCurve(curve)
    }

    /// The curves of the two halves when a dot is added `fraction` of the
    /// way along a segment with `curve`: together they keep its exact shape
    /// (a piece of an exponential is an exponential of the piece's length).
    public static func splitCurve(_ curve: Double, at fraction: Double) -> (before: Double, after: Double) {
        let fraction = min(1.0, max(0.0, fraction))
        return (curve * fraction, curve * (1.0 - fraction))
    }

    public static func level(at time: Double, in points: [VolumeAutomationPoint]) -> Double {
        points.withUnsafeBufferPointer { level(at: time, in: $0) }
    }
}
