import SwiftUI

/// A lower clip heard through the fades of the clip a canvas draws.
public struct CrossfadeLayer: Equatable, Identifiable {
    let cache: WaveformCache
    let sampleRate: Double
    /// Seconds in the file at the clip's start.
    let sourceStart: Double
    /// The clip's own gain (linear).
    let level: Double
    let envelope: ClipLayering.Envelope

    public var id: UUID { envelope.span.id }

    public static func == (lhs: CrossfadeLayer, rhs: CrossfadeLayer) -> Bool {
        lhs.cache === rhs.cache && lhs.sampleRate == rhs.sampleRate && lhs.sourceStart == rhs.sourceStart
            && lhs.level == rhs.level && lhs.envelope == rhs.envelope
    }

    /// The clips heard together with `clip` while it fades: those under it.
    @MainActor
    static func layers(under clip: AudioClip, clips: [AudioClip], spans: [ClipLayerSpan]) -> [CrossfadeLayer] {
        guard !clip.isMuted, clip.fadeInDuration > 0 || clip.fadeOutDuration > 0,
              let index = spans.firstIndex(where: { $0.id == clip.id }) else { return [] }
        let upper = spans[index]
        return spans[..<index].compactMap { span in
            guard !span.isMuted, span.start < upper.end, span.end > upper.start,
                  let lower = clips.first(where: { $0.id == span.id }), !lower.isFileMissing,
                  let envelope = ClipLayering.Envelope(spans, clip: span.id) else { return nil }
            return CrossfadeLayer(
                cache: lower.waveformCache, sampleRate: lower.sampleRate > 0 ? lower.sampleRate : 48000.0,
                sourceStart: lower.sourceStartTime, level: pow(10.0, lower.gainDB / 20.0), envelope: envelope)
        }
    }
}

/// Compared with `==` (use `.equatable()`), so a parent redrawn for another
/// reason — a zoom step, a track resize — does not redraw the waveform when
/// nothing it draws has changed.
public struct WaveformCanvas: View, Equatable {
    @ObservedObject public var waveformCache: WaveformCache
    /// Only the part inside its `drawWindow` is drawn.
    @ObservedObject public var drawWindow: DrawWindowState
    /// Timeline seconds at the canvas's left edge.
    public let timelineOrigin: Double
    /// Stretches the drawn waveform while a scale change is previewed.
    public let scalePreview: PreviewScale
    public let trackColor: Color
    public let sampleRate: Double
    public let pixelsPerSecond: CGFloat
    public let sampleOffset: Double
    public let visibleDuration: Double?
    public let channelIndex: Int?
    public let verticalScale: CGFloat
    /// Playback gain, measured from the clip's start at the first visible
    /// sample; the waveform is drawn at the level it will actually be heard.
    public let envelope: ClipLayering.Envelope?
    /// Parts left blank, in seconds from the canvas's left edge.
    public let hiddenRanges: [ClosedRange<Double>]
    /// Clips below, added to the waveform where they are heard with it.
    public let crossfades: [CrossfadeLayer]
    /// `verticalScale` without the clip's own gain, for `crossfades`.
    public let crossfadeScale: CGFloat
    /// The parts to draw while silence is being stripped.
    let silenceCuts: SilenceCuts?
    /// Counts changes of the `crossfades` waveforms, to draw again.
    @State private var crossfadeChanges = 0

    init(
        waveformCache: WaveformCache,
        trackColor: Color,
        sampleRate: Double = 48000.0,
        pixelsPerSecond: CGFloat = 80.0,
        sampleOffset: Double = 0.0,
        visibleDuration: Double? = nil,
        channelIndex: Int? = nil,
        verticalScale: CGFloat = 1.0,
        envelope: ClipLayering.Envelope? = nil,
        hiddenRanges: [ClosedRange<Double>] = [],
        crossfades: [CrossfadeLayer] = [],
        crossfadeScale: CGFloat = 1.0,
        silenceCuts: SilenceCuts? = nil,
        drawWindow: DrawWindowState? = nil,
        timelineOrigin: Double = 0.0,
        scalePreview: PreviewScale? = nil
    ) {
        self.scalePreview = scalePreview ?? .none
        self.waveformCache = waveformCache
        self.drawWindow = drawWindow ?? .unbounded
        self.timelineOrigin = timelineOrigin
        self.trackColor = trackColor
        self.sampleRate = sampleRate
        self.pixelsPerSecond = pixelsPerSecond
        self.sampleOffset = max(0.0, sampleOffset)
        self.visibleDuration = visibleDuration
        self.channelIndex = channelIndex
        self.verticalScale = verticalScale
        self.envelope = envelope
        self.hiddenRanges = hiddenRanges
        self.crossfades = crossfades
        self.crossfadeScale = crossfadeScale
        self.silenceCuts = silenceCuts
    }

    public static func == (lhs: WaveformCanvas, rhs: WaveformCanvas) -> Bool {
        lhs.waveformCache === rhs.waveformCache
            && lhs.drawWindow === rhs.drawWindow
            && lhs.scalePreview === rhs.scalePreview
            && lhs.trackColor == rhs.trackColor
            && lhs.sampleRate == rhs.sampleRate
            && lhs.pixelsPerSecond == rhs.pixelsPerSecond
            && lhs.sampleOffset == rhs.sampleOffset
            && lhs.visibleDuration == rhs.visibleDuration
            && lhs.channelIndex == rhs.channelIndex
            && lhs.verticalScale == rhs.verticalScale
            && lhs.envelope == rhs.envelope
            && lhs.hiddenRanges == rhs.hiddenRanges
            && lhs.crossfades == rhs.crossfades
            && lhs.crossfadeScale == rhs.crossfadeScale
            && lhs.silenceCuts == rhs.silenceCuts
            && lhs.timelineOrigin == rhs.timelineOrigin
    }

    public var body: some View {
        let _ = crossfadeChanges
        Canvas { context, size in
            let coarse = waveformCache.peaks(for: channelIndex)
            guard !coarse.isEmpty, pixelsPerSecond > 0 else { return }
            let fine = waveformCache.finePeaks(for: channelIndex)

            let centerY = size.height / 2.0
            let maxAmplitude = (size.height / 2.0) * 0.92 * verticalScale
            let rate = sampleRate > 0 ? sampleRate : 48000.0
            let pointsPerSecond = Double(pixelsPerSecond)
            // Samples covered by one point-wide column.
            let samplesPerColumn = rate / pointsPerSecond

            // Draw center reference line
            var centerLine = Path()
            centerLine.move(to: CGPoint(x: 0, y: centerY))
            centerLine.addLine(to: CGPoint(x: size.width, y: centerY))
            if silenceCuts == nil { context.stroke(centerLine, with: .color(Color.white.opacity(0.12)), lineWidth: 1) }

            // The coarse level while each of its peaks fits in a column;
            // zoomed in further, the fine level (when loaded), so the
            // waveform keeps one peak per column instead of stretching.
            let useFine = !fine.isEmpty && samplesPerColumn < Double(waveformCache.samplesPerPeak)
            let samplesPerPeak = Double(useFine ? WaveformCache.fineSamplesPerPeak : waveformCache.samplesPerPeak)
            let peakCount = useFine ? fine.count : coarse.count

            // Columns from the canvas's left edge (= `sampleOffset`), only
            // inside the clip's visible part and the draw window.
            let startSample = sampleOffset * rate
            let clipColumns = visibleDuration.map { $0 * pointsPerSecond }
                ?? (Double(peakCount) * samplesPerPeak - startSample) / samplesPerColumn
            // Clamped as Doubles first: the unbounded window is ±infinity
            // once scaled, which Int() cannot take.
            let window = drawWindow.range
            let columnLimit = max(0.0, min(Double(size.width), clipColumns))
            let windowStart = (window.lowerBound - timelineOrigin) * pointsPerSecond
            let windowEnd = (window.upperBound - timelineOrigin) * pointsPerSecond
            let firstColumn = Int(floor(max(0.0, min(columnLimit, windowStart))))
            let lastColumn = Int(ceil(max(0.0, min(columnLimit, windowEnd))))
            guard firstColumn < lastColumn else { return }

            // Zoomed in past the fine level, the raw samples of the visible
            // part (read in the background; the fine level until then).
            let fineSamples = Double(WaveformCache.fineSamplesPerPeak)
            var samples: [Float] = []
            var samplesStart = 0
            if useFine && samplesPerColumn < fineSamples {
                let neededStart = Int(startSample + Double(firstColumn) * samplesPerColumn)
                let neededEnd = Int(ceil(startSample + Double(lastColumn) * samplesPerColumn))
                let requestStart = max(0, neededStart - 1)
                waveformCache.requestSamples(requestStart..<max(requestStart, neededEnd))
                if let window = waveformCache.sampleWindow {
                    samples = window.samples(for: channelIndex)
                    samplesStart = window.startFrame
                }
            }

            let mixers = crossfades.compactMap { layer in
                CrossfadeReader(
                    layer, channel: channelIndex, secondsPerColumn: 1.0 / pointsPerSecond,
                    visible: (timelineOrigin + Double(firstColumn) / pointsPerSecond)...(timelineOrigin + Double(lastColumn) / pointsPerSecond))
            }

            // One rectangle per column, from its lowest to its highest
            // sample (true extremes, so zoomed in the bars follow the wave
            // instead of all rising from the centre line), as the waveform
            // is heard (envelope gain).
            var bars = Path()
            for column in firstColumn..<lastColumn {
                if !hiddenRanges.isEmpty {
                    let time = (Double(column) + 0.5) / pointsPerSecond
                    if hiddenRanges.contains(where: { $0.contains(time) }) { continue }
                }
                var cutGain = 1.0
                if let silenceCuts {
                    guard let gain = silenceCuts.gain(at: (Double(column) + 0.5) / pointsPerSecond) else { continue }
                    cutGain = gain
                }
                let columnStart = startSample + Double(column) * samplesPerColumn
                var low: Float = .infinity
                var high: Float = -.infinity
                // Frames of this column relative to the sample window; the
                // previous sample is included so neighbouring columns join.
                let sampleFirst = Int(columnStart) - 1 - samplesStart
                let sampleLast = Int(ceil(columnStart + samplesPerColumn)) - samplesStart
                if !samples.isEmpty, sampleFirst >= 0, sampleLast <= samples.count {
                    for index in sampleFirst..<max(sampleFirst + 1, sampleLast) {
                        let value = samples[index]
                        low = Swift.min(low, value)
                        high = Swift.max(high, value)
                    }
                } else {
                    let first = max(0, Int(columnStart / samplesPerPeak))
                    guard first < peakCount else { break }
                    let last = min(peakCount, max(first + 1, Int(ceil((columnStart + samplesPerColumn) / samplesPerPeak))))
                    if useFine {
                        for index in first..<last {
                            let peak = fine[index]
                            low = Swift.min(low, peak.minValue)
                            high = Swift.max(high, peak.maxValue)
                        }
                    } else {
                        for index in first..<last {
                            let peak = coarse[index]
                            low = Swift.min(low, peak.min)
                            high = Swift.max(high, peak.max)
                        }
                    }
                }
                let gain = envelope.map {
                    CGFloat($0.gain(at: $0.span.start + (Double(column) + 0.5) / pointsPerSecond))
                } ?? CGFloat(cutGain)
                var topY = centerY - CGFloat(high) * maxAmplitude * gain
                var bottomY = centerY - CGFloat(low) * maxAmplitude * gain
                if !mixers.isEmpty {
                    // In a crossfade, the sum of what is heard.
                    let columnTime = timelineOrigin + Double(column) / pointsPerSecond
                    let middleTime = columnTime + 0.5 / pointsPerSecond
                    let heard = mixers.compactMap { mixer -> (CrossfadeReader, Double)? in
                        let level = mixer.layer.envelope.gain(at: middleTime) * mixer.layer.level * Double(crossfadeScale)
                        return level > 0 ? (mixer, level) : nil
                    }
                    if !heard.isEmpty {
                        let ownLevel = Double(verticalScale * gain)
                        var lowest = Double.infinity
                        var highest = -Double.infinity
                        if !samples.isEmpty, sampleFirst >= 0, sampleLast <= samples.count,
                           heard.allSatisfy({ $0.0.hasSamples(from: columnTime - 1.0 / rate, to: columnTime + 1.0 / pointsPerSecond) }) {
                            for index in sampleFirst..<max(sampleFirst + 1, sampleLast) {
                                let time = timelineOrigin + (Double(index + samplesStart) - startSample) / rate
                                var value = Double(samples[index]) * ownLevel
                                for (mixer, level) in heard { value += mixer.sample(at: time) * level }
                                lowest = Swift.min(lowest, value)
                                highest = Swift.max(highest, value)
                            }
                        } else {
                            // Only extremes are known: the middles add up, the
                            // widths as unrelated sounds do.
                            var middle = Double(high + low) / 2.0 * ownLevel
                            var square = pow(Double(high - low) / 2.0 * ownLevel, 2)
                            for (mixer, level) in heard {
                                guard let peak = mixer.extremes(at: columnTime) else { continue }
                                middle += Double(peak.high + peak.low) / 2.0 * level
                                square += pow(Double(peak.high - peak.low) / 2.0 * level, 2)
                            }
                            lowest = middle - square.squareRoot()
                            highest = middle + square.squareRoot()
                        }
                        let unit = (size.height / 2.0) * 0.92
                        topY = centerY - CGFloat(highest) * unit
                        bottomY = centerY - CGFloat(lowest) * unit
                    }
                }
                // At least 1 pt thick, around the value (silence: the centre line).
                if bottomY - topY < 1.0 {
                    let middle = (topY + bottomY) / 2.0
                    topY = middle - 0.5
                    bottomY = middle + 0.5
                }
                // Kept inside the lane when the vertical zoom pushes peaks past it.
                topY = min(max(0.0, topY), size.height)
                bottomY = min(max(0.0, bottomY), size.height)
                guard bottomY > topY else { continue }
                bars.addRect(CGRect(x: CGFloat(column), y: topY, width: 1.0, height: bottomY - topY))
            }

            let gradient = Gradient(colors: [
                trackColor.opacity(0.95),
                trackColor.opacity(0.6)
            ])
            context.fill(
                bars,
                with: .linearGradient(
                    gradient,
                    startPoint: CGPoint(x: 0, y: 0),
                    endPoint: CGPoint(x: 0, y: size.height)
                )
            )
        }
        .background {
            ForEach(crossfades) { layer in
                Color.clear.onReceive(layer.cache.objectWillChange) { crossfadeChanges &+= 1 }
            }
        }
        .modifier(VerticalStretch(preview: scalePreview, anchor: .center))
        .clipped()
    }
}

/// Reads a lower clip's waveform by timeline position, at the same level of
/// detail as `WaveformCanvas`.
@MainActor
private struct CrossfadeReader {
    let layer: CrossfadeLayer
    private let samplesPerColumn: Double
    private let coarse: [PeakPoint]
    private let fine: [CompactPeak]
    private let useFine: Bool
    private var samples: [Float] = []
    private var samplesStart = 0

    /// Nil when nothing of the clip is in `visible` (timeline seconds).
    init?(_ layer: CrossfadeLayer, channel: Int?, secondsPerColumn: Double, visible: ClosedRange<Double>) {
        let from = max(visible.lowerBound, layer.envelope.span.start)
        let to = min(visible.upperBound, layer.envelope.span.end)
        guard from < to else { return nil }
        self.layer = layer
        samplesPerColumn = layer.sampleRate * secondsPerColumn
        coarse = layer.cache.peaks(for: channel)
        fine = layer.cache.finePeaks(for: channel)
        useFine = !fine.isEmpty && samplesPerColumn < Double(layer.cache.samplesPerPeak)
        if useFine && samplesPerColumn < Double(WaveformCache.fineSamplesPerPeak) {
            let start = max(0, Int(position(from)) - 1)
            layer.cache.requestSamples(start..<max(start, Int(ceil(position(to)))))
            if let window = layer.cache.sampleWindow {
                samples = window.samples(for: channel)
                samplesStart = window.startFrame
            }
        }
    }

    /// The frame of the file heard at `time`.
    private func position(_ time: Double) -> Double {
        (time - layer.envelope.span.start + layer.sourceStart) * layer.sampleRate
    }

    func hasSamples(from: Double, to: Double) -> Bool {
        // The clip's edges may cut a column: the rest of it is silent.
        let first = position(max(from, layer.envelope.span.start))
        let last = position(min(to, layer.envelope.span.end))
        return !samples.isEmpty && Int(first) >= samplesStart && Int(last) <= samplesStart + samples.count
    }

    func sample(at time: Double) -> Double {
        let place = position(time) - Double(samplesStart)
        let index = Int(floor(place))
        guard index >= 0, index < samples.count else { return 0 }
        let next = index + 1 < samples.count ? samples[index + 1] : samples[index]
        return Double(samples[index]) + Double(next - samples[index]) * (place - Double(index))
    }

    func extremes(at time: Double) -> (low: Float, high: Float)? {
        let size = Double(useFine ? WaveformCache.fineSamplesPerPeak : layer.cache.samplesPerPeak)
        let count = useFine ? fine.count : coarse.count
        let start = max(0, position(time))
        let first = Int(start / size)
        guard first < count else { return nil }
        let last = min(count, max(first + 1, Int(ceil((start + samplesPerColumn) / size))))
        var low = Float.infinity
        var high = -Float.infinity
        for index in first..<last {
            low = Swift.min(low, useFine ? fine[index].minValue : coarse[index].min)
            high = Swift.max(high, useFine ? fine[index].maxValue : coarse[index].max)
        }
        return (low, high)
    }
}

/// Fade-in and fade-out lines across a clip's full height, following each
/// fade's curve (gain 0 at the bottom, 1 at the top).
public struct FadeLinesOverlay: View {
    let fadeInWidth: CGFloat
    let fadeOutWidth: CGFloat
    let fadeInCurve: FadeCurve
    let fadeOutCurve: FadeCurve

    public init(fadeInWidth: CGFloat, fadeOutWidth: CGFloat, fadeInCurve: FadeCurve, fadeOutCurve: FadeCurve) {
        self.fadeInWidth = fadeInWidth
        self.fadeOutWidth = fadeOutWidth
        self.fadeInCurve = fadeInCurve
        self.fadeOutCurve = fadeOutCurve
    }

    public var body: some View {
        Canvas { context, size in
            let steps = 32
            if fadeInWidth > 0.0 {
                let width = min(size.width, fadeInWidth)
                var path = Path()
                for step in 0...steps {
                    let ramp = Double(step) / Double(steps)
                    let point = CGPoint(x: width * CGFloat(ramp), y: size.height * CGFloat(1.0 - fadeInCurve.value(ramp)))
                    step == 0 ? path.move(to: point) : path.addLine(to: point)
                }
                context.stroke(path, with: .color(Color.white.opacity(0.85)), lineWidth: 1.5)
            }
            if fadeOutWidth > 0.0 {
                let startX = max(0.0, size.width - fadeOutWidth)
                var path = Path()
                for step in 0...steps {
                    let progress = Double(step) / Double(steps)
                    let point = CGPoint(
                        x: startX + (size.width - startX) * CGFloat(progress),
                        y: size.height * CGFloat(1.0 - fadeOutCurve.value(1.0 - progress))
                    )
                    step == 0 ? path.move(to: point) : path.addLine(to: point)
                }
                context.stroke(path, with: .color(Color.white.opacity(0.85)), lineWidth: 1.5)
            }
        }
        .allowsHitTesting(false)
    }
}
