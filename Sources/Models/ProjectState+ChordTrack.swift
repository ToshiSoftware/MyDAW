import AppKit
import Foundation

/// The chord track (one per project, under the ruler): adding and removing
/// it, and editing its chords. Chord edits are Undo steps like clip edits;
/// adding or removing the track itself is not undone, as with tracks.
extension ProjectState {
    // MARK: Units

    /// Seconds in one quarter-note beat (the unit of chord positions).
    var secondsPerQuarterBeat: Double {
        60.0 / max(20.0, min(400.0, audioEngine.bpm))
    }

    /// One beat of the meter, in quarter-note beats (the snap step).
    var chordGridBeats: Double {
        4.0 / Double(max(1, audioEngine.meter.beatUnit))
    }

    var chordBarBeats: Double {
        audioEngine.meter.quarterNotesPerBar
    }

    /// Shortest chord: one beat of the meter with snap, else a sixteenth.
    var chordMinimumLength: Double {
        snapToGrid ? chordGridBeats : ChordTrack.minimumLengthBeats
    }

    func snappedChordBeat(_ beat: Double) -> Double {
        let beat = max(0, beat)
        guard snapToGrid else { return beat }
        let grid = chordGridBeats
        return (beat / grid).rounded() * grid
    }

    // MARK: Track

    public func addChordTrack() {
        guard chordTrack == nil else { return }
        chordTrack = ChordTrack()
    }

    /// Removes the chord track and its chords (not undoable).
    public func removeChordTrack() {
        guard chordTrack != nil else { return }
        chordTrack = nil
    }

    /// Asks before removing a chord track that has chords.
    public func confirmRemoveChordTrack() {
        guard let chordTrack else { return }
        if !chordTrack.chords.isEmpty {
            let alert = NSAlert()
            alert.messageText = String(localized: "Delete the chord track?")
            alert.informativeText = String(localized: "Its chords are deleted too. This cannot be undone.")
            alert.alertStyle = .warning
            alert.addButton(withTitle: String(localized: "Delete"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        removeChordTrack()
    }

    // MARK: Chords

    /// A new chord at `beat`: from the bar (or, without snap, the beat) it
    /// falls in, one bar long, shortened to the free space. Nil when there
    /// is no room (a chord is already there).
    func chordSlot(atBeat beat: Double) -> (start: Double, length: Double)? {
        guard let chordTrack, chordTrack.chord(atBeat: beat) == nil else { return nil }
        let bar = chordBarBeats
        var start = snapToGrid ? (max(0, beat) / bar).rounded(.down) * bar : max(0, beat)
        let gap = chordTrack.gap(around: beat)
        start = max(start, gap.start)
        let end = min(start + bar, gap.end)
        guard end - start >= ChordTrack.minimumLengthBeats - 1e-9 else { return nil }
        return (start, end - start)
    }

    @discardableResult
    public func addChord(atBeat beat: Double, name: String) -> ChordEvent? {
        guard let chordTrack, let slot = chordSlot(atBeat: beat) else { return nil }
        let chord = ChordEvent(startBeat: slot.start, lengthBeats: slot.length, name: name)
        beginClipEdit()
        chordTrack.insert(chord)
        endClipEdit()
        return chord
    }

    /// Puts a chord exactly where asked (external control), cutting the
    /// span free: chords it covers are removed, chords it overlaps are
    /// shortened.
    @discardableResult
    func placeChord(startBeat: Double, lengthBeats: Double, name: String) -> ChordEvent? {
        guard let chordTrack, lengthBeats > 1e-6 else { return nil }
        let chord = ChordEvent(startBeat: max(0, startBeat), lengthBeats: lengthBeats, name: name)
        beginClipEdit()
        chordTrack.chords = clearedChords(chordTrack.chords, for: chord) + [chord]
        chordTrack.chords.sort { $0.startBeat < $1.startBeat }
        endClipEdit()
        return chord
    }

    /// `chords` with the span of `chord` made free.
    func clearedChords(_ chords: [ChordEvent], for chord: ChordEvent) -> [ChordEvent] {
        var result: [ChordEvent] = []
        for var other in chords where other.id != chord.id {
            if other.endBeat <= chord.startBeat || other.startBeat >= chord.endBeat {
                result.append(other)
            } else if other.startBeat < chord.startBeat {
                // Starts before: keep its head.
                other.lengthBeats = chord.startBeat - other.startBeat
                result.append(other)
            } else if other.endBeat > chord.endBeat {
                // Ends after: keep its tail.
                other.lengthBeats = other.endBeat - chord.endBeat
                other.startBeat = chord.endBeat
                result.append(other)
            }
        }
        return result
    }

    public func renameChord(id: UUID, to name: String) {
        guard let chordTrack, var chord = chordTrack.chord(withID: id) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard chord.name != trimmed else { return }
        chord.name = trimmed
        beginClipEdit()
        chordTrack.replace(chord)
        endClipEdit()
    }

    public func deleteChords(ids: Set<UUID>) {
        guard let chordTrack, !ids.isEmpty else { return }
        beginClipEdit()
        chordTrack.remove(ids: ids)
        endClipEdit()
    }

    /// Delete key: removes the selected chords. False when none is selected.
    public func deleteSelectedChords() -> Bool {
        guard let chordTrack, !chordTrack.selectedIDs.isEmpty, chordTrack.editingID == nil else { return false }
        deleteChords(ids: chordTrack.selectedIDs)
        return true
    }

    public func clearChordSelection() {
        guard let chordTrack, !chordTrack.selectedIDs.isEmpty else { return }
        chordTrack.selectedIDs = []
    }
}
