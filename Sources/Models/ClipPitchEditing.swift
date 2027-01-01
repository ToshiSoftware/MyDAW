import Foundation

/// The Change Pitch window: values entered for the clips it was opened for.
/// The clips change only with `ProjectState.applyClipPitch`.
@MainActor
final class ClipPitchEditor: ObservableObject {
    static let semitoneRange = -12...12
    static let centRange = -99...99

    /// Those that go together in a group in one set. By ID: an edit taken
    /// back puts new clips with the same IDs in their place.
    let sets: [[UUID]]
    /// Nil while the clips differ and nothing was entered. Each stays as it
    /// is in a clip then. Both together keep within ±12 semitones.
    @Published var semitones: Int? {
        didSet {
            guard let semitones, abs(semitones) >= Self.semitoneRange.upperBound, let cents, cents * semitones > 0 else { return }
            self.cents = 0
        }
    }
    @Published var cents: Int? {
        didSet {
            guard let cents, let semitones, abs(semitones) >= Self.semitoneRange.upperBound, cents * semitones > 0 else { return }
            self.cents = 0
        }
    }
    @Published var keepsFormants: Bool?
    /// The pitch heard now, such as "A3 −18"; nil when there is none to show.
    @Published fileprivate(set) var presentPitch: String?
    fileprivate var pitchSearch: Task<Void, Never>?

    var clipCount: Int { sets.reduce(0) { $0 + $1.count } }

    init(sets: [[UUID]], pitches: [ClipPitch?]) {
        self.sets = sets
        func shared<Value: Equatable>(_ values: [Value]) -> Value? {
            values.dropFirst().allSatisfy { $0 == values.first } ? values.first : nil
        }
        let values = pitches.map { $0?.cents ?? 0 }
        semitones = shared(values.map { $0 / 100 })
        cents = shared(values.map { $0 % 100 })
        keepsFormants = shared(pitches.map { $0?.keepsFormants ?? false })
    }

    /// The pitch a clip that now has `pitch` gets.
    func pitch(changing pitch: ClipPitch?) -> ClipPitch? {
        let present = pitch?.cents ?? 0
        return ClipPitch(
            cents: (semitones ?? present / 100) * 100 + (cents ?? present % 100),
            keepsFormants: keepsFormants ?? pitch?.keepsFormants ?? false)
    }

    func resetToZero() {
        semitones = 0
        cents = 0
    }

    /// "A3 −18", from a frequency; octaves counted as in the tuner.
    static func name(ofFrequency frequency: Double) -> String? {
        guard let note = TunerNote(frequency: frequency, calibration: 440, mode: .chromatic) else { return nil }
        let cents = Int(note.cents.rounded())
        return "\(note.name)\(note.octave) " + (cents > 0 ? "+" : cents < 0 ? "−" : "±") + "\(abs(cents))"
    }
}

extension ClipPitch {
    /// In semitones, as on the clip: "+3", "−0.2", "+3 F" with the formants kept.
    var label: String {
        let whole = abs(cents) / 100, rest = abs(cents) % 100
        let decimals = rest == 0 ? "" : rest % 10 == 0 ? ".\(rest / 10)" : String(format: ".%02d", rest)
        return (cents < 0 ? "−" : "+") + "\(whole)" + decimals + (keepsFormants ? " F" : "")
    }
}

extension ProjectState {
    var canChangeClipPitch: Bool { !audioEngine.isRecording && !audioEngine.isRecordingLocked }

    /// Opens the window that changes the pitch of the menu's clips.
    func showClipPitch(trackId: UUID, clipId: UUID) {
        guard canChangeClipPitch else { return }
        cancelStripSilence()
        closeClipPitch()
        selectForMenu(trackId: trackId, clipId: clipId)
        let targets = menuTargets(trackId: trackId, clipId: clipId).filter { !$0.clip.isFileMissing }
        guard !targets.isEmpty else { return }
        let sets = groupedClips(targets)
        let editor = ClipPitchEditor(
            sets: sets.map { $0.map(\.clip.id) }, pitches: sets.flatMap { $0 }.map(\.clip.tempo?.pitch))
        clipPitchEditor = editor
        findPresentPitch(for: editor)
        ClipPitchWindow.shared.show(editor, for: self)
    }

    /// Values that were not applied are dropped.
    func closeClipPitch() {
        guard let editor = clipPitchEditor, !isApplyingClipPitch else { return }
        editor.pitchSearch?.cancel()
        clipPitchEditor = nil
        ClipPitchWindow.shared.close()
    }

    /// The clips of the window that are still there, in its sets.
    private func clipPitchTargets(_ editor: ClipPitchEditor) -> [[(track: AudioTrack, clip: AudioClip)]] {
        let ids = Set(editor.sets.flatMap { $0 })
        var found: [UUID: (track: AudioTrack, clip: AudioClip)] = [:]
        for track in tracks {
            for clip in track.clips where ids.contains(clip.id) { found[clip.id] = (track, clip) }
        }
        return editor.sets.map { $0.compactMap { found[$0] } }.filter { !$0.isEmpty }
    }

    /// Whether Apply would change a clip.
    func changesClipPitch(_ editor: ClipPitchEditor) -> Bool {
        clipPitchTargets(editor).contains { $0.contains { editor.pitch(changing: $0.clip.tempo?.pitch) != $0.clip.tempo?.pitch } }
    }

    /// One undo step. The window stays open for another try, also when the
    /// conversion was cancelled.
    func applyClipPitch() {
        guard let editor = clipPitchEditor, canChangeClipPitch, changesClipPitch(editor) else { return }
        isApplyingClipPitch = true
        setPitch(of: clipPitchTargets(editor).flatMap { $0 }) { editor.pitch(changing: $0.tempo?.pitch) }
        isApplyingClipPitch = false
        editor.objectWillChange.send()
        findPresentPitch(for: editor)
    }

    /// Only for one clip, or clips that go together: several have several.
    private func findPresentPitch(for editor: ClipPitchEditor) {
        editor.pitchSearch?.cancel()
        editor.presentPitch = nil
        let sets = clipPitchTargets(editor)
        guard sets.count == 1, let clip = sets[0].first?.clip else { return }
        let url = clip.fileURL, start = clip.sourceStartTime, duration = clip.duration
        editor.pitchSearch = Task { [weak editor] in
            let frequency = await Task.detached(priority: .userInitiated) {
                BasePitch.steadyPitch(in: url, start: start, duration: duration)
            }.value
            guard !Task.isCancelled else { return }
            editor?.presentPitch = frequency.flatMap(ClipPitchEditor.name)
        }
    }
}
