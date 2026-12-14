import SwiftUI
import AppKit
import Combine

/// Status bar item: "CPU [bar] 34% ● Dropout".
///
/// A plain AppKit view. The load changes up to 10 times a second, and any
/// SwiftUI view changing that often — even in a hosting view of its own —
/// made SwiftUI lay out the whole main window again. On a large project that
/// kept the main thread busy while stopped and clicks answered about half a
/// second late. SwiftUI gets the monitor as a plain reference, so it does
/// not observe it.
struct AudioLoadIndicator: NSViewRepresentable {
    let monitor: AudioLoadMonitor

    func makeNSView(context: Context) -> AudioLoadIndicatorView {
        AudioLoadIndicatorView(monitor: monitor)
    }

    func updateNSView(_ view: AudioLoadIndicatorView, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: AudioLoadIndicatorView, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }
}

final class AudioLoadIndicatorView: NSView, NSViewToolTipOwner {
    private let monitor: AudioLoadMonitor
    private var subscription: AnyCancellable?
    private var load: Double = 0
    private var isShowingDropout = false
    private var toolTipTag: NSView.ToolTipTag?

    private static let barWidth: CGFloat = 64
    private static let spacing: CGFloat = 6
    private static let percentWidth: CGFloat = 32
    private static let height: CGFloat = 14
    private static let textColor = NSColor.white.withAlphaComponent(0.85)
    private static let labelFont = NSFont.systemFont(ofSize: 10, weight: .semibold)
    private static let percentFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
    private static let dropoutFont = NSFont.systemFont(ofSize: 10, weight: .bold)

    private let cpuLabel = NSAttributedString(
        string: "CPU",
        attributes: [.font: AudioLoadIndicatorView.labelFont, .foregroundColor: AudioLoadIndicatorView.textColor]
    )
    private let dropoutLabel = NSAttributedString(
        string: String(localized: "Dropout"),
        attributes: [.font: AudioLoadIndicatorView.dropoutFont, .foregroundColor: NSColor.systemRed]
    )
    /// Test mode is on (see AudioLoadMonitor.testOffsetDefaultsKey).
    private let testLabel: NSAttributedString?

    init(monitor: AudioLoadMonitor) {
        self.monitor = monitor
        testLabel = monitor.testOffsetPercent > 0
            ? NSAttributedString(
                string: "TEST +\(monitor.testOffsetPercent)%",
                attributes: [.font: NSFont.systemFont(ofSize: 9, weight: .bold), .foregroundColor: NSColor.black]
            )
            : nil
        super.init(frame: .zero)
        subscription = monitor.objectWillChange.sink { [weak self] _ in
            // objectWillChange comes before the new value is stored.
            DispatchQueue.main.async { self?.refresh() }
        }
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }
    // Mouse clicks go to the views underneath.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func refresh() {
        let newLoad = monitor.load
        let newDropout = monitor.isShowingDropout
        guard newLoad != load || newDropout != isShowingDropout else { return }
        load = newLoad
        isShowingDropout = newDropout
        needsDisplay = true
    }

    private var testLabelWidth: CGFloat {
        testLabel.map { $0.size().width + 6 + Self.spacing } ?? 0
    }

    override var intrinsicContentSize: NSSize {
        // Space for the dropout mark stays reserved so the status bar does
        // not shift.
        let width = cpuLabel.size().width + Self.spacing + testLabelWidth + Self.barWidth + Self.spacing
            + Self.percentWidth + Self.spacing + 7 + 3 + dropoutLabel.size().width
        return NSSize(width: ceil(width), height: Self.height)
    }

    override func layout() {
        super.layout()
        if let toolTipTag { removeToolTip(toolTipTag) }
        toolTipTag = addToolTip(bounds, owner: self, userData: nil)
    }

    private func drawText(_ text: NSAttributedString, x: CGFloat) {
        let size = text.size()
        text.draw(at: NSPoint(x: x, y: (bounds.height - size.height) / 2))
    }

    override func draw(_ dirtyRect: NSRect) {
        var x: CGFloat = 0
        drawText(cpuLabel, x: x)
        x += cpuLabel.size().width + Self.spacing

        if let testLabel {
            let size = testLabel.size()
            let box = NSRect(x: x, y: (bounds.height - size.height) / 2, width: size.width + 6, height: size.height)
            NSColor.systemYellow.setFill()
            NSBezierPath(roundedRect: box, xRadius: 2, yRadius: 2).fill()
            testLabel.draw(at: NSPoint(x: x + 3, y: box.minY))
            x += box.width + Self.spacing
        }

        let track = NSRect(x: x, y: (bounds.height - 7) / 2, width: Self.barWidth, height: 7)
        NSColor.white.withAlphaComponent(0.12).setFill()
        NSBezierPath(roundedRect: track, xRadius: 3.5, yRadius: 3.5).fill()
        let fillWidth = Self.barWidth * CGFloat(min(1.0, load))
        if fillWidth > 0 {
            Self.color(for: load).setFill()
            let fill = NSRect(x: track.minX, y: track.minY, width: fillWidth, height: track.height)
            let radius = min(3.5, fillWidth / 2)
            NSBezierPath(roundedRect: fill, xRadius: radius, yRadius: radius).fill()
        }
        x += Self.barWidth + Self.spacing

        let percent = NSAttributedString(
            string: "\(Int((load * 100).rounded()))%",
            attributes: [.font: Self.percentFont, .foregroundColor: Self.textColor]
        )
        drawText(percent, x: x + Self.percentWidth - percent.size().width)
        x += Self.percentWidth + Self.spacing

        if isShowingDropout {
            NSColor.systemRed.setFill()
            NSBezierPath(ovalIn: NSRect(x: x, y: (bounds.height - 7) / 2, width: 7, height: 7)).fill()
            drawText(dropoutLabel, x: x + 7 + 3)
        }
    }

    func view(
        _ view: NSView,
        stringForToolTip tag: NSView.ToolTipTag,
        point: NSPoint,
        userData data: UnsafeMutableRawPointer?
    ) -> String {
        onMainThread { Self.toolTip(for: self.monitor) }
    }

    @MainActor
    private static func toolTip(for monitor: AudioLoadMonitor) -> String {
        func percent(_ value: Double) -> Int { Int((value * 100).rounded()) }
        var lines = [
            String(localized: "Audio processing load: \(percent(monitor.averageLoad))% (peak \(percent(monitor.peakLoad))%)"),
            String(localized: "MyDAW CPU usage (all cores): \(percent(monitor.processCPU))%"),
            String(localized: "Dropouts since launch: \(monitor.dropoutCount)")
        ]
        if let last = monitor.lastDropoutDate {
            let time = DateFormatter.localizedString(from: last, dateStyle: .none, timeStyle: .medium)
            lines.append(String(localized: "Last dropout: \(time)"))
        }
        return lines.joined(separator: "\n")
    }

    /// Green while there is room, through yellow and orange to red as the
    /// cycle fills up.
    private static func color(for load: Double) -> NSColor {
        let stops: [(at: Double, rgb: (Double, Double, Double))] = [
            (0.0, (0.30, 0.82, 0.40)),
            (0.6, (0.95, 0.85, 0.25)),
            (0.8, (1.00, 0.55, 0.15)),
            (1.0, (0.95, 0.22, 0.22))
        ]
        let value = min(1.0, max(0.0, load))
        for (lower, upper) in zip(stops, stops.dropFirst()) where value <= upper.at {
            let t = (value - lower.at) / (upper.at - lower.at)
            return NSColor(
                srgbRed: lower.rgb.0 + (upper.rgb.0 - lower.rgb.0) * t,
                green: lower.rgb.1 + (upper.rgb.1 - lower.rgb.1) * t,
                blue: lower.rgb.2 + (upper.rgb.2 - lower.rgb.2) * t,
                alpha: 1
            )
        }
        let last = stops[stops.count - 1].rgb
        return NSColor(srgbRed: last.0, green: last.1, blue: last.2, alpha: 1)
    }
}
