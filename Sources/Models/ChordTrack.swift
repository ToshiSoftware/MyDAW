import Foundation

/// One chord name on the chord track: a box from `startBeat` lasting
/// `lengthBeats`, both in quarter-note beats like the song flags, so the
/// boxes follow a tempo change.
public struct ChordEvent: Codable, Hashable, Identifiable {
    public var id: UUID
    public var startBeat: Double
    public var lengthBeats: Double
    public var name: String

    public init(id: UUID = UUID(), startBeat: Double, lengthBeats: Double, name: String) {
        self.id = id
        self.startBeat = startBeat
        self.lengthBeats = lengthBeats
        self.name = name
    }

    public var endBeat: Double { startBeat + lengthBeats }
}

/// The chord track as saved in the project file (absent when there is none).
public struct ChordTrackDocument: Codable, Hashable {
    public var chords: [ChordEvent]

    public init(chords: [ChordEvent]) {
        self.chords = chords
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // In time order and without overlaps, whatever an edited file says.
        let decoded = try values.decodeIfPresent([ChordEvent].self, forKey: .chords) ?? []
        chords = ChordTrack.normalized(decoded)
    }
}

/// The project's single chord track, shown under the ruler. Its own
/// ObservableObject, so editing chords redraws the chord lane and not the
/// arranger.
@MainActor
public final class ChordTrack: ObservableObject {
    /// Fixed height of the lane (it does not follow the track height zoom).
    public static let laneHeight: CGFloat = 26
    /// Shortest chord, in quarter-note beats, when the grid is off.
    public static let minimumLengthBeats = 0.25

    /// In time order, never overlapping.
    @Published public var chords: [ChordEvent]
    @Published public var selectedIDs: Set<UUID> = []
    /// The chord whose name is being typed.
    @Published public var editingID: UUID?

    public init(chords: [ChordEvent] = []) {
        self.chords = Self.normalized(chords)
    }

    public var document: ChordTrackDocument { ChordTrackDocument(chords: chords) }

    public func chord(withID id: UUID) -> ChordEvent? {
        chords.first { $0.id == id }
    }

    /// The chord at `beat`, if any.
    public func chord(atBeat beat: Double) -> ChordEvent? {
        chords.first { beat >= $0.startBeat && beat < $0.endBeat }
    }

    /// The free span around `beat` (or around the chord `excluding`):
    /// from the end of the chord before to the start of the chord after.
    public func gap(around beat: Double, excluding id: UUID? = nil) -> (start: Double, end: Double) {
        var start = 0.0
        var end = Double.greatestFiniteMagnitude
        for chord in chords where chord.id != id {
            if chord.endBeat <= beat + 1e-9 { start = max(start, chord.endBeat) }
            if chord.startBeat >= beat - 1e-9 { end = min(end, chord.startBeat) }
        }
        return (start, end)
    }

    /// Replaces a chord (same ID) and keeps the order.
    public func replace(_ chord: ChordEvent) {
        guard let index = chords.firstIndex(where: { $0.id == chord.id }) else { return }
        chords[index] = chord
        chords.sort { $0.startBeat < $1.startBeat }
    }

    public func insert(_ chord: ChordEvent) {
        chords.append(chord)
        chords.sort { $0.startBeat < $1.startBeat }
    }

    public func remove(ids: Set<UUID>) {
        chords.removeAll { ids.contains($0.id) }
        selectedIDs.subtract(ids)
    }

    /// Sorted, with positive lengths, and each chord cut where the next starts.
    nonisolated static func normalized(_ chords: [ChordEvent]) -> [ChordEvent] {
        var sorted = chords
            .filter { $0.startBeat.isFinite && $0.lengthBeats.isFinite }
            .map { chord -> ChordEvent in
                var chord = chord
                chord.startBeat = ProjectFileLimits.beats(chord.startBeat)
                chord.lengthBeats = ProjectFileLimits.beats(chord.lengthBeats)
                return chord
            }
            .sorted { $0.startBeat < $1.startBeat }
        for index in sorted.indices.dropLast() {
            let next = sorted[index + 1].startBeat
            if sorted[index].endBeat > next {
                sorted[index].lengthBeats = next - sorted[index].startBeat
            }
        }
        return sorted.filter { $0.lengthBeats > 1e-6 }
    }
}
