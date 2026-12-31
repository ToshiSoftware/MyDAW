import SwiftUI
import AppKit

/// The Strip Silence window. It leaves the main window usable, to scroll,
/// zoom and play while the sliders are moved.
@MainActor
final class SilenceStripWindow: NSObject, NSWindowDelegate {
    static let shared = SilenceStripWindow()
    private(set) var window: NSWindow?
    private weak var projectState: ProjectState?

    func show(_ preview: SilencePreview, for projectState: ProjectState) {
        self.projectState = projectState
        let content = NSHostingView(rootView: SilenceStripView(
            preview: preview,
            apply: { [weak projectState] in projectState?.applyStripSilence() },
            cancel: { [weak projectState] in projectState?.cancelStripSilence() }))
        let window = self.window ?? makeWindow()
        window.contentView = content
        window.setContentSize(content.fittingSize)
        window.makeKeyAndOrderFront(nil)
    }

    func close() {
        window?.orderOut(nil)
        window?.contentView = nil
    }

    /// The close button cancels.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        projectState?.cancelStripSilence()
        return false
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 260),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = String(localized: "Strip Silence")
        window.isReleasedWhenClosed = false
        window.delegate = self
        // As plug-in windows: Space runs the transport, above the main window.
        window.identifier = AudioEngineManager.pluginWindowIdentifier
        window.level = NSApp.isActive ? .floating : .normal
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.center()
        window.setFrameAutosaveName("MyDAWStripSilenceWindow")
        self.window = window
        return window
    }
}

private struct SilenceStripView: View {
    @ObservedObject var preview: SilencePreview
    let apply: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Cuts silent parts out of the clips. The fades are added outside the detected sound. The recording itself is not changed.")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 10) {
                row("Threshold", value: String(format: "%.1f dB", preview.settings.thresholdDB)) {
                    Slider(value: rounded(\.thresholdDB, to: 0.5), in: SilenceSettings.thresholdRange)
                }
                row("Minimum Silence", value: Self.time(preview.settings.minimumSilence)) {
                    Slider(value: scaled(\.minimumSilence, in: SilenceSettings.minimumSilenceRange, power: 3), in: 0...1)
                }
                row("Fade Time", value: Self.time(preview.settings.fade)) {
                    Slider(value: scaled(\.fade, in: SilenceSettings.fadeRange, power: 3), in: 0...1)
                }
                row("Fade Curve", value: curveName) {
                    HStack(spacing: 8) {
                        Slider(value: $preview.settings.midpoint, in: FadeCurve.midpointRange)
                        CurveIcon(curve: preview.settings.curve).frame(width: 26, height: 18)
                    }
                }
            }
            HStack {
                Text(summary)
                    .font(.system(size: 11))
                    .foregroundColor(preview.isAllSilent ? .orange : .secondary)
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("OK", action: apply)
                    .keyboardShortcut(.defaultAction)
                    .disabled(preview.isAllSilent || !preview.changesAnything)
            }
        }
        .padding(16)
        .frame(width: 460)
    }

    private func row<Control: View>(_ name: LocalizedStringKey, value: String, @ViewBuilder _ control: () -> Control) -> some View {
        GridRow {
            Text(name).font(.system(size: 12))
            control()
            Text(value)
                .font(.system(size: 12).monospacedDigit())
                .frame(width: 92, alignment: .trailing)
        }
    }

    private var summary: String {
        if preview.isAllSilent { return String(localized: "All of it is below the threshold.") }
        if !preview.changesAnything { return String(localized: "Nothing to remove with these settings.") }
        return String(localized: "\(preview.clipIDs.count) → \(preview.pieceCount) clips, \(String(format: "%.1f", preview.removedDuration)) s removed")
    }

    private var curveName: String {
        let curve = preview.settings.curve
        switch curve {
        case .bend(let midpoint) where midpoint != 0.5: return String(format: "%.1f dB", 20.0 * log10(midpoint))
        default: return curve.title
        }
    }

    private static func time(_ seconds: Double) -> String {
        seconds < 1.0 ? String(format: "%.0f ms", seconds * 1000.0) : String(format: "%.2f s", seconds)
    }

    private func rounded(_ value: WritableKeyPath<SilenceSettings, Double>, to step: Double) -> Binding<Double> {
        Binding { preview.settings[keyPath: value] } set: { preview.settings[keyPath: value] = ($0 / step).rounded() * step }
    }

    /// A slider with finer steps at short times, to whole milliseconds.
    private func scaled(_ value: WritableKeyPath<SilenceSettings, Double>, in range: ClosedRange<Double>, power: Double) -> Binding<Double> {
        let width = range.upperBound - range.lowerBound
        return Binding {
            pow(max(0.0, (preview.settings[keyPath: value] - range.lowerBound) / width), 1.0 / power)
        } set: {
            preview.settings[keyPath: value] = ((range.lowerBound + pow($0, power) * width) * 1000.0).rounded() / 1000.0
        }
    }
}

/// A fade-in of the chosen shape.
private struct CurveIcon: View {
    let curve: FadeCurve

    var body: some View {
        Canvas { context, size in
            var path = Path()
            for step in 0...24 {
                let ramp = Double(step) / 24.0
                let point = CGPoint(x: size.width * ramp, y: size.height * (1.0 - curve.value(ramp)))
                step == 0 ? path.move(to: point) : path.addLine(to: point)
            }
            context.stroke(path, with: .color(.primary), lineWidth: 1.5)
        }
    }
}

/// A clip in its lane while Strip Silence is open: the boxes that will be left
/// with their waveform and fades, and the threshold.
struct SilencePreviewClipView: View {
    @EnvironmentObject var timelineGeometry: TimelineGeometry
    @EnvironmentObject var drawWindow: DrawWindowState
    @ObservedObject var preview: SilencePreview
    let clip: AudioClip
    let track: AudioTrack
    let projectState: ProjectState
    let height: CGFloat

    var body: some View {
        let pps = projectState.pixelsPerSecond
        let boxHeight = max(20.0, height)
        let channels: [Int?] = track.channelMode == .stereo ? [0, 1] : [nil]
        if let cuts = preview.cuts[clip.id] {
            VStack(spacing: 1) {
                ForEach(channels.indices, id: \.self) { index in
                    WaveformCanvas(
                        waveformCache: clip.waveformCache,
                        trackColor: track.color,
                        sampleRate: clip.sampleRate,
                        pixelsPerSecond: pps,
                        sampleOffset: clip.sourceStartTime,
                        visibleDuration: clip.duration,
                        channelIndex: channels[index],
                        verticalScale: projectState.waveformVerticalScale * CGFloat(pow(10.0, clip.gainDB / 20.0)),
                        silenceCuts: cuts,
                        drawWindow: projectState.waveformDrawWindow,
                        timelineOrigin: clip.startTime,
                        scalePreview: projectState.waveformScalePreview
                    )
                    .equatable()
                    .overlay { thresholdLines(cuts.thresholdDB, pps: pps) }
                }
            }
            .background { boxes(cuts, pps: pps, isFill: true) }
            .overlay { boxes(cuts, pps: pps, isFill: false) }
            .frame(width: max(4.0, CGFloat(clip.duration) * pps), height: boxHeight)
            .opacity(clip.isMuted ? 0.35 : 1.0)
            .offset(x: CGFloat(clip.startTime) * pps)
            .allowsHitTesting(false)
        }
    }

    /// The part on screen, in seconds from the clip's start: zoomed in, a
    /// clip is millions of points long.
    private var visible: ClosedRange<Double> {
        let from = max(0.0, drawWindow.range.lowerBound - clip.startTime)
        return from...max(from, min(clip.duration, drawWindow.range.upperBound - clip.startTime))
    }

    private func thresholdLines(_ thresholdDB: Double, pps: CGFloat) -> some View {
        let visible = visible
        return Canvas { context, size in
            let level = CGFloat(pow(10.0, thresholdDB / 20.0)) * size.height / 2.0 * 0.92 * projectState.waveformVerticalScale
            guard level < size.height / 2.0 else { return }
            var path = Path()
            for y in [size.height / 2.0 - level, size.height / 2.0 + level] {
                path.move(to: CGPoint(x: CGFloat(visible.lowerBound) * pps, y: y))
                path.addLine(to: CGPoint(x: CGFloat(visible.upperBound) * pps, y: y))
            }
            context.stroke(path, with: .color(.yellow.opacity(0.7)), lineWidth: 1)
        }
    }

    private func boxes(_ cuts: SilenceCuts, pps: CGFloat, isFill: Bool) -> some View {
        let visible = visible
        return Canvas { context, size in
            var outlines = Path()
            var fades = Path()
            for piece in cuts.pieces where piece.end >= visible.lowerBound && piece.start <= visible.upperBound {
                // Ends off the screen are drawn just outside it.
                let margin = 20.0 / Double(pps)
                let start = CGFloat(max(piece.start, visible.lowerBound - margin)) * pps
                let end = CGFloat(min(piece.end, visible.upperBound + margin)) * pps
                outlines.addRoundedRect(
                    in: CGRect(x: start, y: 0, width: max(1.0, end - start), height: size.height).insetBy(dx: isFill ? 0 : 0.5, dy: isFill ? 0 : 0.5),
                    cornerSize: CGSize(width: 3, height: 3))
                guard !isFill else { continue }
                func addFade(from edge: Double, length: Double, _ curve: FadeCurve) {
                    guard length != 0, abs(length) * Double(pps) >= 1.0 else { return }
                    let curve = curve.resolved(crossfade: false)
                    for step in 0...24 {
                        let ramp = Double(step) / 24.0
                        let point = CGPoint(x: CGFloat(edge + length * ramp) * pps, y: size.height * CGFloat(1.0 - curve.value(ramp)))
                        step == 0 ? fades.move(to: point) : fades.addLine(to: point)
                    }
                }
                addFade(from: piece.start, length: piece.fadeIn, piece.fadeInCurve)
                addFade(from: piece.end, length: -piece.fadeOut, piece.fadeOutCurve)
            }
            if isFill {
                context.fill(outlines, with: .color(track.color.opacity(0.16)))
            } else {
                context.stroke(outlines, with: .color(.white), lineWidth: 1.5)
                context.stroke(fades, with: .color(.white.opacity(0.85)), lineWidth: 1.5)
            }
        }
    }
}
