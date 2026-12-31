import Foundation

/// Shape of a clip's fade-in or fade-out.
public enum FadeCurve: Codable, Equatable, Sendable {
    /// Linear against silence, equal-power where it crosses a lower clip.
    case auto
    /// sin/cos quarter wave: constant power across a crossfade.
    case equalPower
    /// Power curve with the given gain at the fade's halfway point:
    /// 0.5 is linear, above bows up (fast start), below sags (slow start).
    case bend(midpoint: Double)

    public static let linear = FadeCurve.bend(midpoint: 0.5)
    public static let midpointRange: ClosedRange<Double> = 0.05...0.95

    /// The concrete curve used for a fade; only `.auto` depends on whether
    /// the fade crosses audio of a lower clip.
    public func resolved(crossfade: Bool) -> FadeCurve {
        self == .auto ? (crossfade ? .equalPower : .linear) : self
    }

    /// Gain at the halfway point of the fade (for a resolved curve).
    public var midpointGain: Double {
        switch self {
        case .auto: return 0.5
        case .equalPower: return sin(Double.pi / 4)
        case .bend(let midpoint): return midpoint
        }
    }

    /// The curve whose halfway gain is `midpoint`, snapping to linear and
    /// equal power when close to them.
    public static func withMidpoint(_ midpoint: Double) -> FadeCurve {
        let value = min(midpointRange.upperBound, max(midpointRange.lowerBound, midpoint))
        if abs(value - FadeCurve.equalPower.midpointGain) < 0.02 { return .equalPower }
        if abs(value - 0.5) < 0.02 { return .linear }
        return .bend(midpoint: value)
    }

    public var title: String {
        switch self {
        case .auto: return String(localized: "Auto")
        case .equalPower: return String(localized: "Equal Power")
        case .bend(let midpoint):
            return midpoint == 0.5 ? String(localized: "Linear") : String(localized: "Custom")
        }
    }

    /// Gain for fade progress `ramp` (0 = silent end, 1 = full level).
    public func value(_ ramp: Double) -> Double {
        let r = min(1.0, max(0.0, ramp))
        switch self {
        case .auto: return r
        case .equalPower: return sin(r * .pi / 2)
        case .bend(let midpoint):
            // r^p passes through (0.5, midpoint). Out of range (a damaged
            // project) it would be no number, or endlessly loud.
            let range = FadeCurve.midpointRange
            let exponent = log(min(range.upperBound, max(range.lowerBound, midpoint))) / log(0.5)
            return pow(r, exponent)
        }
    }
}

/// Fade lengths (seconds) and shapes for a clip's two edges.
public struct ClipFadeSettings: Codable, Equatable, Sendable {
    public var inDuration: Double
    public var outDuration: Double
    public var inCurve: FadeCurve
    public var outCurve: FadeCurve

    /// Longest fade a dialog or a project file can ask for.
    public static let maximumDuration = 10.0

    public init(
        inDuration: Double = ClipLayering.seamFadeDuration, outDuration: Double = ClipLayering.seamFadeDuration,
        inCurve: FadeCurve = .auto, outCurve: FadeCurve = .auto
    ) {
        self.inDuration = inDuration
        self.outDuration = outDuration
        self.inCurve = inCurve
        self.outCurve = outCurve
    }

    public func duration(atStart: Bool) -> Double { atStart ? inDuration : outDuration }
    public func curve(atStart: Bool) -> FadeCurve { atStart ? inCurve : outCurve }

    /// With both lengths within range (values from a file).
    var limited: ClipFadeSettings {
        func limit(_ value: Double) -> Double {
            value.isFinite ? min(max(0.0, value), Self.maximumDuration) : ClipLayering.seamFadeDuration
        }
        var copy = self
        copy.inDuration = limit(inDuration)
        copy.outDuration = limit(outDuration)
        return copy
    }
}

/// Timeline extent of one clip, in layer order (later clips are on top).
public struct ClipLayerSpan: Sendable, Equatable {
    public let id: UUID
    public let start: Double
    public let end: Double
    public let fadeIn: Double
    public let fadeOut: Double
    public let isMuted: Bool
    public let fadeInCurve: FadeCurve
    public let fadeOutCurve: FadeCurve

    public init(
        id: UUID,
        start: Double,
        end: Double,
        fadeIn: Double,
        fadeOut: Double,
        isMuted: Bool,
        fadeInCurve: FadeCurve = .auto,
        fadeOutCurve: FadeCurve = .auto
    ) {
        self.id = id
        self.start = start
        self.end = end
        self.fadeIn = fadeIn
        self.fadeOut = fadeOut
        self.isMuted = isMuted
        self.fadeInCurve = fadeInCurve
        self.fadeOutCurve = fadeOutCurve
    }
}

/// Overlap rules shared by playback and drawing: where clips overlap, the
/// upper (later) clip plays and the lower one is silenced. Across the upper
/// clip's fades the lower clip gets the complementary fade, so the upper
/// clip's fade handles act as crossfades. The fade's `FadeCurve` sets the
/// shape of both sides. Nothing is stored; it is derived
/// from clip positions, so moving or deleting the upper clip restores the
/// lower one.
public enum ClipLayering {
    public enum SegmentKind: Equatable, Sendable {
        /// Clip plays untouched (unity envelope).
        case plain
        /// Fully covered by an upper clip: not scheduled at all.
        case hidden
        /// Needs a per-sample envelope (own fades and/or crossfades).
        case shaped
    }

    public struct Segment: Equatable, Sendable {
        public let start: Double
        public let end: Double
        public let kind: SegmentKind
    }

    @MainActor
    public static func spans(for clips: [AudioClip]) -> [ClipLayerSpan] {
        clips.map { clip in
            let available = clip.originalDuration > 0.0
                ? min(clip.duration, max(0.0, clip.originalDuration - clip.sourceStartTime))
                : clip.duration
            return ClipLayerSpan(
                id: clip.id,
                start: clip.startTime,
                end: clip.startTime + max(0.0, available),
                fadeIn: clip.fadeInDuration,
                fadeOut: clip.fadeOutDuration,
                isMuted: clip.isMuted,
                fadeInCurve: clip.fadeInCurve,
                fadeOutCurve: clip.fadeOutCurve
            )
        }
    }

    /// MIDI clips for the layer-order rules only (in ticks, without fades):
    /// overlapping MIDI clips all sound.
    @MainActor
    public static func spans(for clips: [MIDIClip]) -> [ClipLayerSpan] {
        clips.map { clip in
            ClipLayerSpan(id: clip.id, start: Double(clip.startTick), end: Double(clip.endTick),
                          fadeIn: 0, fadeOut: 0, isMuted: clip.isMuted)
        }
    }

    // MARK: - Envelopes

    private static func clamp01(_ value: Double) -> Double {
        min(1.0, max(0.0, value))
    }

    private static func fadeInRamp(_ span: ClipLayerSpan, _ t: Double) -> Double {
        span.fadeIn > 0 ? clamp01((t - span.start) / span.fadeIn) : 1.0
    }

    private static func fadeOutRamp(_ span: ClipLayerSpan, _ t: Double) -> Double {
        span.fadeOut > 0 ? clamp01((span.end - t) / span.fadeOut) : 1.0
    }

    /// True when the fade crosses audio of a lower clip (a crossfade) rather
    /// than silence; `.auto` curves pick their shape from this.
    private static func isCrossfade(_ spans: [ClipLayerSpan], _ index: Int, atStart: Bool) -> Bool {
        let span = spans[index]
        let from = atStart ? span.start : span.end - span.fadeOut
        let to = atStart ? span.start + span.fadeIn : span.end
        return spans[..<index].contains { lower in
            !lower.isMuted && lower.start < max(to, from + 1e-6) && lower.end > from
        }
    }

    private static func curve(_ spans: [ClipLayerSpan], _ index: Int, atStart: Bool) -> FadeCurve {
        let span = spans[index]
        return (atStart ? span.fadeInCurve : span.fadeOutCurve)
            .resolved(crossfade: isCrossfade(spans, index, atStart: atStart))
    }

    /// Gain the lower clip keeps under an upper clip's fade: the same curve
    /// mirrored in time (so equal power gives sin/cos, linear gives 1 - r).
    private static func complement(_ ramp: Double, curve: FadeCurve) -> Double {
        curve.value(1.0 - ramp)
    }

    /// The fade shape to draw for a clip edge, with `.auto` resolved.
    public static func resolvedCurve(_ spans: [ClipLayerSpan], clip id: UUID, atStart: Bool) -> FadeCurve {
        guard let index = spans.firstIndex(where: { $0.id == id }) else { return .linear }
        return curve(spans, index, atStart: atStart)
    }

    /// The clip's own fade envelope at `t` (1 outside its fades).
    private static func ownGain(_ spans: [ClipLayerSpan], _ index: Int, _ t: Double) -> Double {
        let span = spans[index]
        let fadeIn = curve(spans, index, atStart: true).value(fadeInRamp(span, t))
        let fadeOut = curve(spans, index, atStart: false).value(fadeOutRamp(span, t))
        return min(fadeIn, fadeOut)
    }

    /// How much of a lower clip an upper clip lets through at `t`.
    private static func mask(_ spans: [ClipLayerSpan], upper index: Int, _ t: Double) -> Double {
        let upper = spans[index]
        guard !upper.isMuted, t >= upper.start, t < upper.end else { return 1.0 }
        let throughIn = complement(fadeInRamp(upper, t), curve: curve(spans, index, atStart: true))
        let throughOut = complement(fadeOutRamp(upper, t), curve: curve(spans, index, atStart: false))
        return max(throughIn, throughOut)
    }

    /// Full envelope of the clip at `t`: own fades times every upper clip's mask.
    public static func gain(_ spans: [ClipLayerSpan], clip id: UUID, at t: Double) -> Double {
        guard let index = spans.firstIndex(where: { $0.id == id }) else { return 1.0 }
        let span = spans[index]
        guard t >= span.start, t < span.end else { return 0.0 }
        var value = ownGain(spans, index, t)
        for upperIndex in spans.indices where upperIndex > index {
            value *= mask(spans, upper: upperIndex, t)
            if value == 0 { break }
        }
        return value
    }

    /// The clip's playback envelope, or nil when it plays at unity
    /// throughout (no fades, nothing on top).
    public static func envelope(_ spans: [ClipLayerSpan], clip id: UUID) -> Envelope? {
        guard let envelope = Envelope(spans, clip: id), envelope.hasShape else { return nil }
        return envelope
    }

    /// `gain(_:clip:at:)` prepared once for one clip, for evaluating it per
    /// peak or per sample: the curves are resolved, only the unmuted clips
    /// above that overlap it are kept, and plain and hidden stretches answer
    /// 1 and 0 without any work. (Looking all of that up on every call cost
    /// a redraw of a track with many faded clips over 100 ms.)
    public struct Envelope: Sendable, Equatable {
        struct UpperMask: Sendable, Equatable {
            let span: ClipLayerSpan
            let fadeInCurve: FadeCurve
            let fadeOutCurve: FadeCurve
        }

        public let span: ClipLayerSpan
        let fadeInCurve: FadeCurve
        let fadeOutCurve: FadeCurve
        let uppers: [UpperMask]
        let segments: [Segment]

        public init?(_ spans: [ClipLayerSpan], clip id: UUID) {
            guard let index = spans.firstIndex(where: { $0.id == id }) else { return nil }
            span = spans[index]
            fadeInCurve = ClipLayering.curve(spans, index, atStart: true)
            fadeOutCurve = ClipLayering.curve(spans, index, atStart: false)
            let span = self.span
            uppers = spans.indices.filter { upperIndex in
                let upper = spans[upperIndex]
                return upperIndex > index && !upper.isMuted && upper.start < span.end && upper.end > span.start
            }.map { upperIndex in
                UpperMask(
                    span: spans[upperIndex],
                    fadeInCurve: ClipLayering.curve(spans, upperIndex, atStart: true),
                    fadeOutCurve: ClipLayering.curve(spans, upperIndex, atStart: false)
                )
            }
            segments = ClipLayering.segments(spans, clip: id)
        }

        /// False when the clip plays at unity throughout.
        public var hasShape: Bool {
            segments.contains { $0.kind != .plain }
        }

        /// The same value as `ClipLayering.gain(_:clip:at:)`.
        public func gain(at t: Double) -> Double {
            guard t >= span.start, t < span.end, !segments.isEmpty else { return 0.0 }
            var low = 0
            var high = segments.count - 1
            while low < high {
                let middle = (low + high + 1) / 2
                if segments[middle].start <= t { low = middle } else { high = middle - 1 }
            }
            switch segments[low].kind {
            case .plain: return 1.0
            case .hidden: return 0.0
            case .shaped: break
            }
            var value = min(
                fadeInCurve.value(ClipLayering.fadeInRamp(span, t)),
                fadeOutCurve.value(ClipLayering.fadeOutRamp(span, t))
            )
            for upper in uppers where t >= upper.span.start && t < upper.span.end {
                value *= max(
                    ClipLayering.complement(ClipLayering.fadeInRamp(upper.span, t), curve: upper.fadeInCurve),
                    ClipLayering.complement(ClipLayering.fadeOutRamp(upper.span, t), curve: upper.fadeOutCurve)
                )
                if value == 0 { break }
            }
            return value
        }
    }

    // MARK: - Segmentation

    /// Splits the clip's audible range into plain / hidden / shaped pieces so
    /// playback can stream plain parts straight from the file, skip hidden
    /// ones, and render envelopes only where needed.
    public static func segments(_ spans: [ClipLayerSpan], clip id: UUID) -> [Segment] {
        guard let index = spans.firstIndex(where: { $0.id == id }) else { return [] }
        let span = spans[index]
        guard span.end > span.start else { return [] }
        let uppers = spans[(index + 1)...].filter { !$0.isMuted && $0.start < span.end && $0.end > span.start }

        var cuts: [Double] = [span.start, span.end, span.start + span.fadeIn, span.end - span.fadeOut]
        for upper in uppers {
            cuts += [upper.start, upper.start + upper.fadeIn, upper.end - upper.fadeOut, upper.end]
        }
        let points = Array(Set(cuts.filter { $0 > span.start && $0 < span.end } + [span.start, span.end])).sorted()

        var result: [Segment] = []
        for (a, b) in zip(points, points.dropFirst()) where b - a > 1e-9 {
            let kind: SegmentKind
            if uppers.contains(where: { $0.start + $0.fadeIn <= a && b <= $0.end - $0.fadeOut }) {
                kind = .hidden
            } else if uppers.allSatisfy({ $0.end <= a || $0.start >= b }),
                      a >= span.start + span.fadeIn, b <= span.end - span.fadeOut {
                kind = .plain
            } else {
                kind = .shaped
            }
            if let last = result.last, last.kind == kind, abs(last.end - a) < 1e-9 {
                result[result.count - 1] = Segment(start: last.start, end: b, kind: kind)
            } else {
                result.append(Segment(start: a, end: b, kind: kind))
            }
        }
        return result
    }

    /// The parts of the clip that lie under upper clips, whatever their
    /// fades, in seconds from the clip's start.
    public static func coveredRanges(_ spans: [ClipLayerSpan], clip id: UUID) -> [ClosedRange<Double>] {
        guard let index = spans.firstIndex(where: { $0.id == id }) else { return [] }
        let span = spans[index]
        return spans[(index + 1)...].compactMap { upper in
            let start = max(span.start, upper.start)
            let end = min(span.end, upper.end)
            return !upper.isMuted && start < end ? (start - span.start)...(end - span.start) : nil
        }
    }

    /// True when the clip's whole fade at one end lies under upper clips,
    /// one or several together.
    public static func isFadeCovered(_ spans: [ClipLayerSpan], clip id: UUID, atStart: Bool, duration: Double) -> Bool {
        guard duration > 0, let span = spans.first(where: { $0.id == id }) else { return false }
        let tolerance = 1e-6
        let length = span.end - span.start
        let start = atStart ? 0 : max(0, length - duration)
        let end = atStart ? min(length, duration) : length
        var reached = start
        for range in coveredRanges(spans, clip: id).sorted(by: { $0.lowerBound < $1.lowerBound }) {
            guard range.lowerBound <= reached + tolerance else { break }
            reached = max(reached, range.upperBound)
        }
        return reached >= end - tolerance
    }

    /// True when the clip's fade at one end cannot be edited: its edge sits
    /// under an upper clip, and no part of the fade shows beside that clip.
    /// What shows is heard with the clip's own fade.
    public static func isFadeLocked(_ spans: [ClipLayerSpan], clip id: UUID, atStart: Bool, duration: Double) -> Bool {
        isEdgeCovered(spans, clip: id, atStart: atStart)
            && (duration <= 0 || isFadeCovered(spans, clip: id, atStart: atStart, duration: duration))
    }

    /// Where on a fade its curve handle goes, as fade progress (0 = silent
    /// end, 1 = full level): halfway, or in the middle of the longest part
    /// that shows when the halfway point lies under an upper clip.
    public static func curveHandleProgress(
        _ spans: [ClipLayerSpan], clip id: UUID, atStart: Bool, duration: Double
    ) -> Double {
        guard duration > 0, let span = spans.first(where: { $0.id == id }) else { return 0.5 }
        let length = span.end - span.start
        // In fade progress, from the clip's edge inwards.
        let covered = coveredRanges(spans, clip: id).map { range in
            atStart
                ? (from: range.lowerBound / duration, to: range.upperBound / duration)
                : (from: (length - range.upperBound) / duration, to: (length - range.lowerBound) / duration)
        }.sorted { $0.from < $1.from }
        guard covered.contains(where: { $0.from < 0.5 && $0.to > 0.5 }) else { return 0.5 }
        var best = (from: 0.5, to: 0.5)
        var reached = 0.0
        for range in covered + [(from: 1.0, to: 1.0)] {
            let end = min(1.0, range.from)
            if end - reached > best.to - best.from { best = (reached, end) }
            reached = max(reached, range.to)
        }
        return (best.from + best.to) / 2.0
    }

    /// True when the clip's edge (start or end) sits under an upper clip.
    public static func isEdgeCovered(_ spans: [ClipLayerSpan], clip id: UUID, atStart: Bool) -> Bool {
        guard let index = spans.firstIndex(where: { $0.id == id }) else { return false }
        let span = spans[index]
        let edge = atStart ? span.start : span.end
        return spans[(index + 1)...].contains { upper in
            !upper.isMuted && upper.start <= edge && edge <= upper.end
        }
    }
}

// MARK: - Layer order

extension ClipLayering {
    /// `ids` (bottom to top) with `targets` moved above all others. They keep
    /// their order among themselves, except that `primary` ends on top.
    public static func raising(_ targets: Set<UUID>, primary: UUID?, in ids: [UUID]) -> [UUID] {
        var raised = ids.filter { targets.contains($0) }
        if let primary, let index = raised.firstIndex(of: primary) {
            raised.append(raised.remove(at: index))
        }
        return ids.filter { !targets.contains($0) } + raised
    }

    /// The number shown on each clip: its place in the track's layer order,
    /// counted through all clips of the track whether they overlap or not.
    /// 1 is the bottom one; a clip in a higher layer has a higher number.
    public static func layerNumbers(_ spans: [ClipLayerSpan]) -> [UUID: Int] {
        Dictionary(spans.enumerated().map { ($1.id, $0 + 1) }, uniquingKeysWith: { _, upper in upper })
    }

    /// The clips lying wholly under other clips and beneath `id` somewhere,
    /// topmost first: they cannot be clicked. Muted clips are drawn too, so
    /// they hide what is below them.
    public static func hiddenClips(_ spans: [ClipLayerSpan], under id: UUID) -> [UUID] {
        guard let top = spans.firstIndex(where: { $0.id == id }) else { return [] }
        return spans[..<top].indices.reversed().filter { index in
            let span = spans[index]
            guard span.start < spans[top].end, span.end > spans[top].start else { return false }
            var covered = span.start
            for upper in spans[(index + 1)...].sorted(by: { $0.start < $1.start }) where upper.start <= covered + 1e-6 {
                covered = max(covered, upper.end)
            }
            return covered >= span.end - 1e-6
        }.map { spans[$0].id }
    }
}

// MARK: - Seams

/// A clip as the seam rules see it: its extent and which audio it plays.
public struct ClipSeamSource: Sendable {
    public let span: ClipLayerSpan
    public let fileURL: URL
    /// Timeline time of the file's first sample.
    public let origin: Double
    public let gainDB: Double

    public init(span: ClipLayerSpan, fileURL: URL, origin: Double, gainDB: Double) {
        self.span = span
        self.fileURL = fileURL
        self.origin = origin
        self.gainDB = gainDB
    }
}

/// An audible clip edge inside another clip: without a fade it can click.
public struct ClipSeam: Sendable {
    public let clipID: UUID
    public let atStart: Bool
    let partnerID: UUID
    /// The edge lies under the partner's fade, rather than on top of it.
    let partnerIsAbove: Bool
    let file: URL
    let partnerFile: URL
    /// The edge's place in the clip's file and in the partner's.
    let filePosition: Double
    let partnerFilePosition: Double
    /// Both clips play the same samples here, so the change is inaudible and
    /// an equal-power crossfade would only add a bump.
    public let isContinuous: Bool

    /// The same seam before and after an edit: the same pair of clips, or
    /// (after a split, which makes new clips) the same pair of audio places.
    func matches(_ other: ClipSeam) -> Bool {
        guard atStart == other.atStart, partnerIsAbove == other.partnerIsAbove else { return false }
        if clipID == other.clipID, partnerID == other.partnerID { return true }
        return file == other.file && partnerFile == other.partnerFile
            && abs(filePosition - other.filePosition) < 1e-4
            && abs(partnerFilePosition - other.partnerFilePosition) < 1e-4
    }
}

extension ClipLayering {
    /// Length of the fade given to a new seam until the user sets another
    /// (as for punch-in takes).
    public static let seamFadeDuration = 0.01

    /// The audible clip edges that lie inside another unmuted clip, in layer
    /// order. An edge where the next piece begins in the same layer (a split)
    /// is none: the sound goes on there.
    ///
    /// An edge under the full level of an upper clip is silent and counts
    /// only for the clips in `moved`: those get their fades wherever the
    /// edge lands, the clips left in place do not.
    public static func seams(_ clips: [ClipSeamSource], moved: Set<UUID> = []) -> [ClipSeam] {
        let spans = clips.map(\.span)
        let tolerance = 1e-6
        var result: [ClipSeam] = []
        for (index, clip) in clips.enumerated() where !clip.span.isMuted && clip.span.end > clip.span.start {
            for atStart in [true, false] {
                let edge = atStart ? clip.span.start : clip.span.end
                let spanning = spans.indices.filter {
                    $0 != index && !spans[$0].isMuted
                        && spans[$0].start < edge - tolerance && spans[$0].end > edge + tolerance
                }
                guard let partner = spanning.last,
                      moved.contains(clip.span.id)
                        || spanning.allSatisfy({ $0 < index || mask(spans, upper: $0, edge) > 1e-6 }) else { continue }
                let continues = spans.indices.contains { other in
                    other != index && !spans[other].isMuted
                        && abs((atStart ? spans[other].end : spans[other].start) - edge) < tolerance
                        && spanning.allSatisfy { ($0 < index) == ($0 < other) }
                }
                guard !continues else { continue }
                let other = clips[partner]
                result.append(ClipSeam(
                    clipID: clip.span.id,
                    atStart: atStart,
                    partnerID: other.span.id,
                    partnerIsAbove: partner > index,
                    file: clip.fileURL,
                    partnerFile: other.fileURL,
                    filePosition: edge - clip.origin,
                    partnerFilePosition: edge - other.origin,
                    isContinuous: partner < index && clip.fileURL == other.fileURL
                        && abs(clip.origin - other.origin) < 1e-5 && clip.gainDB == other.gainDB
                ))
            }
        }
        return result
    }

    /// The seams of `after` that `before` did not have and whose edge has no
    /// fade. A seam that was there keeps its hard cut: it may be wanted. So
    /// does one between clips of a `wanted` set.
    public static func seamsNeedingFade(before: [ClipSeamSource], after: [ClipSeamSource], wanted: [[ClipSeamSource]] = [], moved: Set<UUID> = []) -> [ClipSeam] {
        let known = seams(before, moved: moved) + wanted.flatMap { seams($0, moved: moved) }
        let spans = Dictionary(after.map { ($0.span.id, $0.span) }, uniquingKeysWith: { first, _ in first })
        return seams(after, moved: moved).filter { seam in
            guard let span = spans[seam.clipID],
                  (seam.atStart ? span.fadeIn : span.fadeOut) == 0 else { return false }
            return !known.contains { $0.matches(seam) }
        }
    }
}
