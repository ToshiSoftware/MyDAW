import Foundation
import Combine

/// What Strip Silence removes and how the new edges fade.
struct SilenceSettings: Equatable {
    /// At or below this level (dBFS, with the clip's gain) is silence.
    var thresholdDB = -72.0
    /// Shorter silences stay (seconds).
    var minimumSilence = 1.0
    /// Length of the fades, which lie outside the sound (seconds).
    var fade = 0.01
    /// The fades' gain halfway (see `FadeCurve.withMidpoint`).
    var midpoint = 0.5

    static let thresholdRange = -90.0...0.0
    static let minimumSilenceRange = 0.05...5.0
    static let fadeRange = 0.0...0.5

    var curve: FadeCurve { FadeCurve.withMidpoint(midpoint) }

    private static let thresholdKey = "MyDAW.stripSilenceThresholdDB"
    private static let minimumKey = "MyDAW.stripSilenceMinimumDuration"
    private static let fadeKey = "MyDAW.stripSilenceFadeMilliseconds"
    private static let midpointKey = "MyDAW.stripSilenceFadeMidpoint"

    /// The values last confirmed.
    static func remembered(in defaults: UserDefaults = .standard) -> SilenceSettings {
        var settings = SilenceSettings()
        func read(_ key: String, _ range: ClosedRange<Double>, _ fallback: Double, scale: Double = 1.0) -> Double {
            guard let value = defaults.object(forKey: key) as? Double, value.isFinite else { return fallback }
            return min(range.upperBound, max(range.lowerBound, value * scale))
        }
        settings.thresholdDB = read(thresholdKey, thresholdRange, settings.thresholdDB)
        settings.minimumSilence = read(minimumKey, minimumSilenceRange, settings.minimumSilence)
        settings.fade = read(fadeKey, fadeRange, settings.fade, scale: 0.001)
        settings.midpoint = read(midpointKey, FadeCurve.midpointRange, settings.midpoint)
        return settings
    }

    func remember(in defaults: UserDefaults = .standard) {
        defaults.set(thresholdDB, forKey: Self.thresholdKey)
        defaults.set(minimumSilence, forKey: Self.minimumKey)
        defaults.set(fade * 1000.0, forKey: Self.fadeKey)
        defaults.set(midpoint, forKey: Self.midpointKey)
    }
}

/// A part of a clip that stays, in seconds from the clip's start.
struct KeptPiece: Equatable {
    var start: Double
    var end: Double
    /// False at an end the piece shares with the clip.
    var isCutAtStart: Bool
    var isCutAtEnd: Bool
}

/// How loud a clip is, block by block (`WaveformCache.fineSamplesPerPeak`).
struct ClipLevels {
    /// Seconds from the clip's start to the first block (0 or less).
    var offset: Double
    var step: Double
    /// The largest absolute sample of any channel, with the clip's gain. The
    /// last value goes on to the clip's end (where the file ends before it).
    var values: [Float]
    /// The clip's length in seconds.
    var length: Double

    @MainActor
    init?(_ clip: AudioClip) {
        let channels = clip.waveformCache.fineChannelPeaks
        guard let count = channels.map(\.count).max(), count > 0, clip.sampleRate > 0, clip.duration > 0 else { return nil }
        step = Double(WaveformCache.fineSamplesPerPeak) / clip.sampleRate
        length = clip.duration
        let first = Int(clip.sourceStartTime / step)
        offset = Double(first) * step - clip.sourceStartTime
        let gain = Float(pow(10.0, clip.gainDB / 20.0))
        // Past the end of the file: silent. One block stands for all of it: a
        // damaged project can hold a clip of years, too long for a value per block.
        let blocks = max(0, Int(((length - offset) / step).rounded(.up)))
        values = [Float](repeating: 0, count: min(blocks, max(0, count - first) + 1))
        for channel in channels {
            for index in values.indices where first + index < channel.count {
                let peak = channel[first + index]
                values[index] = max(values[index], max(-peak.minValue, peak.maxValue) * gain)
            }
        }
    }

    init(offset: Double = 0, step: Double, values: [Float], length: Double) {
        self.offset = offset
        self.step = step
        self.values = values
        self.length = length
    }

    /// Adds a clip that is cut at the same places: a place is silent only
    /// where both are.
    mutating func merge(_ other: ClipLevels) {
        // The other file may go on after this one's end; again a silent block
        // for the rest.
        let otherEnd = other.offset + Double(other.values.count) * other.step
        let blocks = max(0, Int(((length - offset) / step).rounded(.up)))
        let needed = min(blocks, max(0, Int(((otherEnd - offset) / step).rounded(.up))) + 1)
        if needed > values.count { values += [Float](repeating: 0, count: needed - values.count) }
        for index in values.indices {
            let start = offset + Double(index) * step
            let first = max(0, Int(((start - other.offset) / other.step).rounded(.down)))
            let last = min(other.values.count, Int(((start + step - other.offset) / other.step).rounded(.up)))
            for place in first..<max(first, last) { values[index] = max(values[index], other.values[place]) }
        }
    }

    /// The parts that stay: the sound, widened by the fades into the silence
    /// next to it. A silence the fades would fill stays as it is. Empty when
    /// all is silent.
    func keptPieces(_ settings: SilenceSettings) -> [KeptPiece] {
        let threshold = Float(pow(10.0, settings.thresholdDB / 20.0))
        // No clip shorter than 20 ms: a shorter sound is widened.
        let shortest = 0.0205
        let fade = max(0.0, settings.fade)
        var pieces: [KeptPiece] = []
        var soundStart: Double? = 0.0
        var index = 0
        while index < values.count {
            guard values[index] <= threshold else { index += 1; continue }
            let first = index
            while index < values.count, values[index] <= threshold { index += 1 }
            let start = max(0.0, offset + Double(first) * step)
            let end = index == values.count ? length : offset + Double(index) * step
            let isAtStart = first == 0, isAtEnd = index == values.count
            if isAtStart && isAtEnd { return [] }
            let fades = isAtStart || isAtEnd ? fade : 2.0 * fade
            guard end - start >= settings.minimumSilence - step / 2, end - start > fades + shortest else { continue }
            if !isAtStart, let from = soundStart {
                pieces.append(KeptPiece(start: from, end: start + fade, isCutAtStart: from > 0, isCutAtEnd: true))
            }
            soundStart = isAtEnd ? nil : end - fade
        }
        if let from = soundStart {
            pieces.append(KeptPiece(start: from, end: length, isCutAtStart: from > 0, isCutAtEnd: false))
        }
        return pieces.map { piece in
            var piece = piece
            let missing = shortest - (piece.end - piece.start)
            guard missing > 0 else { return piece }
            // Only cut ends can go outwards.
            switch (piece.isCutAtStart, piece.isCutAtEnd) {
            case (true, true):
                piece.start = max(0.0, piece.start - missing / 2)
                piece.end = min(length, piece.start + shortest)
            case (true, false): piece.start = max(0.0, piece.start - missing)
            case (false, true): piece.end = min(length, piece.end + missing)
            case (false, false): break
            }
            return piece
        }
    }
}

/// How a clip's waveform is drawn while silence is being stripped: what stays,
/// with the fades each piece will have.
struct SilenceCuts: Equatable {
    struct Piece: Equatable {
        let start: Double
        let end: Double
        let fadeIn: Double
        let fadeOut: Double
        let fadeInCurve: FadeCurve
        let fadeOutCurve: FadeCurve
    }

    /// In order of time, in seconds from the clip's start.
    let pieces: [Piece]
    let thresholdDB: Double

    @MainActor
    init(_ kept: [KeptPiece], of clip: AudioClip, _ settings: SilenceSettings) {
        thresholdDB = settings.thresholdDB
        pieces = kept.map { piece in
            // A group's clips may differ in length by a hair.
            let end = piece.isCutAtEnd ? piece.end : clip.duration
            let length = end - piece.start
            return Piece(
                start: piece.start, end: end,
                fadeIn: min(length, piece.isCutAtStart ? settings.fade : clip.fadeInDuration),
                fadeOut: min(length, piece.isCutAtEnd ? settings.fade : clip.fadeOutDuration),
                fadeInCurve: piece.isCutAtStart ? settings.curve : clip.fadeInCurve,
                fadeOutCurve: piece.isCutAtEnd ? settings.curve : clip.fadeOutCurve)
        }
    }

    /// The gain at a place in the clip; nil where the clip is cut away.
    func gain(at time: Double) -> Double? {
        var low = 0, high = pieces.count
        while low < high {
            let middle = (low + high) / 2
            if pieces[middle].end <= time { low = middle + 1 } else { high = middle }
        }
        guard low < pieces.count, pieces[low].start <= time else { return nil }
        let piece = pieces[low]
        let fadeIn = piece.fadeIn > 0 ? piece.fadeInCurve.value((time - piece.start) / piece.fadeIn) : 1.0
        let fadeOut = piece.fadeOut > 0 ? piece.fadeOutCurve.value((piece.end - time) / piece.fadeOut) : 1.0
        return min(fadeIn, fadeOut)
    }
}

/// Strip Silence while its window is open. The clips themselves stay as they
/// are until OK; their lanes draw `cuts` instead.
@MainActor
final class SilencePreview: ObservableObject {
    /// One clip, or clips of a group that go together.
    struct Target {
        let members: [(track: AudioTrack, clip: AudioClip)]
        let levels: ClipLevels
    }

    @Published var settings: SilenceSettings {
        didSet { if settings != oldValue { update() } }
    }
    @Published private(set) var cuts: [UUID: SilenceCuts] = [:]
    private(set) var kept: [[KeptPiece]] = []
    let targets: [Target]
    let clipIDs: Set<UUID>
    /// Where each clip was when the window opened.
    private let places: [UUID: [Double]]

    init?(_ sets: [[(track: AudioTrack, clip: AudioClip)]], settings: SilenceSettings) {
        targets = sets.compactMap { set in
            let levels = set.map { ClipLevels($0.clip) }
            guard var merged = levels.first ?? nil, !levels.contains(where: { $0 == nil }) else { return nil }
            for other in levels.dropFirst() { if let other { merged.merge(other) } }
            return Target(members: set, levels: merged)
        }
        guard !targets.isEmpty else { return nil }
        let clips = targets.flatMap { $0.members.map(\.clip) }
        clipIDs = Set(clips.map(\.id))
        places = Dictionary(clips.map { ($0.id, Self.place(of: $0)) }, uniquingKeysWith: { first, _ in first })
        self.settings = settings
        update()
    }

    private static func place(of clip: AudioClip) -> [Double] {
        [clip.startTime, clip.sourceStartTime, clip.duration, clip.gainDB]
    }

    private func update() {
        kept = targets.map { $0.levels.keptPieces(settings) }
        var cuts: [UUID: SilenceCuts] = [:]
        for (target, pieces) in zip(targets, kept) {
            for member in target.members { cuts[member.clip.id] = SilenceCuts(pieces, of: member.clip, settings) }
        }
        self.cuts = cuts
    }

    /// True while every clip is as it was when the window opened.
    var isCurrent: Bool {
        targets.allSatisfy { target in
            target.members.allSatisfy { member in
                member.track.clips.contains { $0 === member.clip } && places[member.clip.id] == Self.place(of: member.clip)
            }
        }
    }

    /// Something is cut away.
    var changesAnything: Bool { kept.contains { $0.count != 1 || $0[0].isCutAtStart || $0[0].isCutAtEnd } }
    var isAllSilent: Bool { kept.allSatisfy(\.isEmpty) }
    /// Clips there will be, on all tracks.
    var pieceCount: Int { zip(targets, kept).reduce(0) { $0 + $1.0.members.count * $1.1.count } }
    /// Seconds cut away (of clips that go together: once).
    var removedDuration: Double {
        zip(targets, kept).reduce(0) { sum, item in
            sum + item.0.levels.length - item.1.reduce(0) { $0 + $1.end - $1.start }
        }
    }
}

extension ProjectState {
    /// Opens the window that cuts the silence out of the menu's clips. Clips
    /// that go together in a group folder are cut alike, where all of them
    /// are silent.
    func showStripSilence(trackId: UUID, clipId: UUID) {
        guard !audioEngine.isRecording else { return }
        cancelStripSilence()
        closeClipPitch()
        selectForMenu(trackId: trackId, clipId: clipId)
        let targets = menuTargets(trackId: trackId, clipId: clipId).filter { !$0.clip.isFileMissing }
        guard let preview = SilencePreview(groupedClips(targets), settings: .remembered()) else { return }
        silencePreview = preview
        SilenceStripWindow.shared.show(preview, for: self)
    }

    /// Closes the window; the clips were never changed.
    func cancelStripSilence() {
        guard silencePreview != nil else { return }
        silencePreview = nil
        SilenceStripWindow.shared.close()
    }

    /// OK: puts the pieces in place of the clips, as one undo step. They
    /// become the selection. The audio files are not changed.
    func applyStripSilence() {
        guard let preview = silencePreview else { return }
        cancelStripSilence()
        guard !audioEngine.isRecording, preview.isCurrent, preview.changesAnything, !preview.isAllSilent else { return }
        preview.settings.remember()
        beginClipEdit()
        var made: Set<UUID> = []
        for target in preview.targets {
            for (track, clip) in target.members {
                guard let cuts = preview.cuts[clip.id] else { continue }
                let pieces = cuts.pieces.compactMap { part -> AudioClip? in
                    guard let piece = clip.piece(from: clip.startTime + part.start, to: clip.startTime + part.end) else { return nil }
                    piece.setFadeInDuration(part.fadeIn)
                    piece.setFadeOutDuration(part.fadeOut)
                    piece.fadeInCurve = part.fadeInCurve
                    piece.fadeOutCurve = part.fadeOutCurve
                    return piece
                }
                track.replaceClip(id: clip.id, with: pieces)
                track.selectedClipIDs.formUnion(pieces.map(\.id))
                made.formUnion(pieces.map(\.id))
            }
        }
        // Their fades were chosen here, also when that is none.
        endClipEdit(keepingFadesOf: made)
        audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
    }
}
