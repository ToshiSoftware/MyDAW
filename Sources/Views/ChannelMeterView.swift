import AppKit

/// IN | graph | OUT of one channel. A plain AppKit view: it redraws 30 times
/// a second, which SwiftUI would pass on to the whole main window
/// (see StereoMeterNSView). This view draws what stands still, and redraws
/// only when that changes; the levels are a clear view on top of it.
final class ChannelMeterView: NSView {
    static let size = NSSize(width: 780, height: 430)

    var reading = ChannelMeterReading() { didSet { levelsView.needsDisplay = true } }
    var inputType = ChannelMeterType.peak
    var outputType = ChannelMeterType.peak
    var source = ChannelMeterGraphSource.output
    var holdsForever = false
    /// After a click changed one of the four above.
    var onChange: (() -> Void)?
    var onResetInput: (() -> Void)?
    var onResetOutput: (() -> Void)?
    var onResetHolds: (() -> Void)?

    private var name = ""
    private var color = NSColor.white
    private var pointer: NSPoint? { didSet { levelsView.needsDisplay = true } }
    private let levelsView = LevelsView()

    private static let graph = NSRect(x: 138, y: 54, width: 518, height: 346)
    private static let inputColumn = NSRect(x: 10, y: 54, width: 100, height: 366)
    private static let outputColumn = NSRect(x: 670, y: 54, width: 100, height: 366)
    private static let barTop: CGFloat = 58
    private static let barHeight: CGFloat = 250
    private static let topLevel = 6.0
    private static let bottomLevel = -96.0

    private static let background = NSColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 1)
    private static let panel = NSColor(srgbRed: 0.13, green: 0.14, blue: 0.16, alpha: 1)
    private static let well = NSColor(srgbRed: 0.03, green: 0.035, blue: 0.045, alpha: 1)
    private static let curve = NSColor(srgbRed: 0.25, green: 0.78, blue: 1, alpha: 1)
    private static let holdCurve = NSColor(srgbRed: 1, green: 0.72, blue: 0.25, alpha: 0.9)

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        levelsView.owner = self
        levelsView.frame = bounds
        levelsView.autoresizingMask = [.width, .height]
        addSubview(levelsView)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
        for (rect, _, tip) in switches { addToolTip(rect, owner: tip as NSString, userData: nil) }
        for column in [Self.inputColumn, Self.outputColumn] {
            addToolTip(Self.meterArea(column), owner: String(localized: "Click to reset the maximum") as NSString, userData: nil)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func show(name: String, color: NSColor) {
        guard name != self.name || color != self.color else { return }
        self.name = name
        self.color = color
        needsDisplay = true
    }

    func clearReading() { reading = ChannelMeterReading() }

    // MARK: Mouse

    private enum Switch: Equatable {
        case source(ChannelMeterGraphSource)
        case hold(Bool)
    }

    private var switches: [(rect: NSRect, action: Switch, tip: String)] {
        [
            (NSRect(x: 458, y: 24, width: 56, height: 18), .source(.input),
             String(localized: "Show what comes into the channel, before its fader and plug-ins")),
            (NSRect(x: 516, y: 24, width: 56, height: 18), .source(.output),
             String(localized: "Show the channel's final output")),
            (NSRect(x: 592, y: 24, width: 34, height: 18), .hold(false),
             String(localized: "The peak curve falls after 3 seconds")),
            (NSRect(x: 628, y: 24, width: 34, height: 18), .hold(true),
             String(localized: "The peak curve stays until the graph is clicked"))
        ]
    }

    private static func typeRect(_ type: ChannelMeterType, in column: NSRect) -> NSRect {
        let index = type.rawValue
        return NSRect(x: column.minX + 6 + CGFloat(index % 2) * 45, y: column.minY + 20 + CGFloat(index / 2) * 17, width: 43, height: 15)
    }

    private static func meterArea(_ column: NSRect) -> NSRect {
        NSRect(x: column.minX, y: column.minY + barTop, width: column.width, height: column.height - barTop)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let hit = switches.first(where: { $0.rect.insetBy(dx: -1, dy: -3).contains(point) }) {
            switch hit.action {
            case .source(let newSource): source = newSource
            case .hold(let forever): holdsForever = forever
            }
            onChange?()
        } else if Self.graph.contains(point) {
            onResetHolds?()
        } else if let type = ChannelMeterType.allCases.first(where: { Self.typeRect($0, in: Self.inputColumn).contains(point) }) {
            inputType = type
            onChange?()
        } else if let type = ChannelMeterType.allCases.first(where: { Self.typeRect($0, in: Self.outputColumn).contains(point) }) {
            outputType = type
            onChange?()
        } else if Self.meterArea(Self.inputColumn).contains(point) {
            onResetInput?()
        } else if Self.meterArea(Self.outputColumn).contains(point) {
            onResetOutput?()
        }
        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        pointer = Self.graph.contains(point) ? point : nil
    }

    override func mouseExited(with event: NSEvent) {
        pointer = nil
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        Self.background.setFill()
        bounds.fill()
        drawHeader()
        drawGraph()
        drawColumn(Self.inputColumn, title: "IN", type: inputType)
        drawColumn(Self.outputColumn, title: "OUT", type: outputType)
    }

    private func drawLevels() {
        drawCurves()
        drawPointer()
        drawLevels(Self.inputColumn, type: inputType, levels: reading.input)
        drawLevels(Self.outputColumn, type: outputType, levels: reading.output)
    }

    final class LevelsView: NSView {
        weak var owner: ChannelMeterView?

        override var isFlipped: Bool { true }
        override var isOpaque: Bool { false }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func draw(_ dirtyRect: NSRect) { owner?.drawLevels() }
    }

    private func drawHeader() {
        color.setFill()
        NSBezierPath(roundedRect: NSRect(x: 12, y: 11, width: 6, height: 32), xRadius: 2, yRadius: 2).fill()
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        NSAttributedString(string: name, attributes: [
            .font: NSFont.systemFont(ofSize: 25, weight: .bold),
            .foregroundColor: NSColor.white,
            .paragraphStyle: paragraph
        ]).draw(in: NSRect(x: 27, y: 10, width: 415, height: 34))

        text("GRAPH", at: NSPoint(x: 458, y: 10), size: 8, weight: .bold, color: .white.withAlphaComponent(0.5))
        text("PEAK HOLD", at: NSPoint(x: 592, y: 10), size: 8, weight: .bold, color: .white.withAlphaComponent(0.5))
        for (rect, action, _) in switches {
            switch action {
            case .source(.input): drawSwitch(rect, "INPUT", isOn: source == .input, color: Self.curve)
            case .source(.output): drawSwitch(rect, "OUTPUT", isOn: source == .output, color: Self.curve)
            case .hold(let forever):
                drawSwitch(rect, forever ? "∞" : "3 s", isOn: holdsForever == forever, color: Self.holdCurve)
            }
        }
    }

    private func drawSwitch(_ rect: NSRect, _ title: String, isOn: Bool, color: NSColor) {
        (isOn ? color : NSColor.white.withAlphaComponent(0.09)).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3).fill()
        text(title, at: NSPoint(x: rect.midX, y: rect.midY), size: 9, weight: .bold,
             color: isOn ? .black : .white.withAlphaComponent(0.65), anchor: .center)
    }

    // MARK: Graph

    private static func x(of frequency: Double) -> CGFloat {
        let fraction = log(frequency / ChannelSpectrum.lowestFrequency)
            / log(ChannelSpectrum.highestFrequency / ChannelSpectrum.lowestFrequency)
        return graph.minX + CGFloat(fraction) * graph.width
    }

    private static func y(of level: Double) -> CGFloat {
        let fraction = (topLevel - min(topLevel, max(bottomLevel, level))) / (topLevel - bottomLevel)
        return graph.minY + CGFloat(fraction) * graph.height
    }

    private func drawGraph() {
        let graph = Self.graph
        Self.well.setFill()
        graph.fill()

        for decade in [10.0, 100, 1_000, 10_000] {
            for step in 1...9 {
                let frequency = decade * Double(step)
                guard frequency > 20, frequency < 20_000 else { continue }
                NSColor.white.withAlphaComponent(step == 1 ? 0.2 : 0.07).setFill()
                NSRect(x: Self.x(of: frequency), y: graph.minY, width: 1, height: graph.height).fill(using: .sourceOver)
            }
        }
        for level in stride(from: 0, through: -90, by: -10) {
            NSColor.white.withAlphaComponent(level == 0 ? 0.3 : 0.09).setFill()
            NSRect(x: graph.minX, y: Self.y(of: Double(level)), width: graph.width, height: 1).fill(using: .sourceOver)
        }

        for level in stride(from: 0, through: -90, by: -10) {
            text("\(level)", at: NSPoint(x: graph.minX - 4, y: Self.y(of: Double(level))), size: 9,
                 color: .white.withAlphaComponent(0.6), anchor: .right)
        }
        for (frequency, label) in [(20.0, "20"), (50, "50"), (100, "100"), (200, "200"), (500, "500"), (1_000, "1k"),
                                   (2_000, "2k"), (5_000, "5k"), (10_000, "10k"), (20_000, "20k")] {
            text(label, at: NSPoint(x: Self.x(of: frequency), y: graph.maxY + 10), size: 9,
                 color: .white.withAlphaComponent(0.6), anchor: .center)
        }
    }

    private func drawCurves() {
        let graph = Self.graph
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: graph).addClip()
        if reading.spectrum.count > 1 {
            let line = path(of: reading.spectrum)
            let area = line.copy() as! NSBezierPath
            area.line(to: NSPoint(x: graph.maxX, y: graph.maxY + 2))
            area.line(to: NSPoint(x: graph.minX, y: graph.maxY + 2))
            area.close()
            // Flat and with plain edges (the line covers them): a gradient
            // cost as much as the rest of the view.
            NSGraphicsContext.current?.shouldAntialias = false
            Self.curve.withAlphaComponent(0.25).setFill()
            area.fill()
            NSGraphicsContext.current?.shouldAntialias = true
            Self.curve.setStroke()
            line.lineWidth = 1.2
            line.stroke()
            Self.holdCurve.setStroke()
            let hold = path(of: reading.holds)
            hold.lineWidth = 1
            hold.stroke()
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    private func path(of levels: [Double]) -> NSBezierPath {
        let path = NSBezierPath()
        let step = Self.graph.width / CGFloat(max(1, levels.count - 1))
        for (index, level) in levels.enumerated() {
            // Silence runs below the graph's edge, not along it.
            let y = level <= Self.bottomLevel ? Self.graph.maxY + 2 : Self.y(of: level)
            let point = NSPoint(x: Self.graph.minX + CGFloat(index) * step, y: y)
            if index == 0 { path.move(to: point) } else { path.line(to: point) }
        }
        path.lineJoinStyle = .round
        return path
    }

    /// Frequency, note and level under the mouse pointer.
    private func drawPointer() {
        guard let pointer else { return }
        let graph = Self.graph
        NSColor.white.withAlphaComponent(0.4).setFill()
        NSRect(x: pointer.x, y: graph.minY, width: 1, height: graph.height).fill(using: .sourceOver)
        let fraction = Double((pointer.x - graph.minX) / graph.width)
        let frequency = ChannelSpectrum.frequency(at: min(1, max(0, fraction)))
        var label = frequency < 1_000 ? String(format: "%.0f Hz", frequency) : String(format: "%.2f kHz", frequency / 1_000)
        label += "  " + Self.note(frequency)
        if !reading.spectrum.isEmpty {
            let level = reading.spectrum[min(reading.spectrum.count - 1, max(0, Int(fraction * Double(reading.spectrum.count - 1) + 0.5)))]
            label += "  " + Self.decibels(level) + " dB"
        }
        let string = attributed(label, size: 11, weight: .semibold, color: .white)
        let size = string.size()
        let box = NSRect(x: graph.maxX - size.width - 18, y: graph.minY + 6, width: size.width + 12, height: size.height + 6)
        NSColor.black.withAlphaComponent(0.7).setFill()
        NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3).fill()
        string.draw(at: NSPoint(x: box.minX + 6, y: box.minY + 3))
    }

    /// The nearest note, with C4 = MIDI 60.
    static func note(_ frequency: Double) -> String {
        let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
        let number = Int((69 + 12 * log2(frequency / 440)).rounded())
        return "\(names[((number % 12) + 12) % 12])\(Int((Double(number) / 12).rounded(.down)) - 1)"
    }

    // MARK: IN and OUT

    private struct Scale {
        /// Level and height (0...1), rising.
        let points: [(level: Double, fraction: Double)]
        let ticks: [Double]
        let yellow: Double
        let red: Double

        func fraction(_ level: Double) -> CGFloat {
            guard level > points[0].level else { return 0 }
            for (low, high) in zip(points, points.dropFirst()) where level <= high.level {
                return CGFloat(low.fraction + (level - low.level) / (high.level - low.level) * (high.fraction - low.fraction))
            }
            return 1
        }
    }

    private static let decibelScale = Scale(
        points: [(-60, 0), (-50, 0.08), (-40, 0.18), (-30, 0.33), (-20, 0.53), (-10, 0.76), (0, 0.93), (6, 1)],
        ticks: [6, 0, -6, -12, -18, -24, -30, -40, -50], yellow: -12, red: -6
    )
    private static let vuScale: Scale = {
        // Even in amplitude, as on the face of a VU meter.
        let levels = [-60.0, -40, -30, -25] + stride(from: -20.0, through: 3, by: 0.5)
        return Scale(points: levels.map { ($0, pow(10, ($0 - 3) / 20)) },
                     ticks: [3, 0, -3, -5, -7, -10, -20], yellow: -3, red: 0)
    }()
    private static let loudnessScale = Scale(
        points: [(-54, 0), (-36, 0.25), (0, 1)],
        ticks: [0, -6, -9, -14, -18, -23, -30, -36, -45], yellow: -14, red: -9
    )

    private static func scale(of type: ChannelMeterType) -> Scale {
        switch type {
        case .peak, .rms: return decibelScale
        case .vu: return vuScale
        case .loudness: return loudnessScale
        }
    }

    /// L and R, or one bar for the loudness of both.
    private static func barRects(in column: NSRect, type: ChannelMeterType) -> [NSRect] {
        let top = column.minY + barTop + 6
        guard type != .loudness else { return [NSRect(x: column.minX + 14, y: top, width: 40, height: barHeight)] }
        return [NSRect(x: column.minX + 10, y: top, width: 22, height: barHeight),
                NSRect(x: column.maxX - 32, y: top, width: 22, height: barHeight)]
    }

    private func drawColumn(_ column: NSRect, title: String, type: ChannelMeterType) {
        Self.panel.setFill()
        NSBezierPath(roundedRect: column, xRadius: 5, yRadius: 5).fill()
        text(title, at: NSPoint(x: column.midX, y: column.minY + 10), size: 13, weight: .black, color: .white, anchor: .center)
        for option in ChannelMeterType.allCases {
            drawSwitch(Self.typeRect(option, in: column), option.title, isOn: option == type, color: .systemGreen)
        }
        let scale = Self.scale(of: type)
        let rects = Self.barRects(in: column, type: type)
        Self.well.setFill()
        rects.forEach { $0.fill() }
        let labelX = type == .loudness ? column.minX + 72 : column.midX
        for tick in scale.ticks {
            text(tick > 0 ? "+\(Int(tick))" : "\(Int(tick))",
                 at: NSPoint(x: labelX, y: rects[0].maxY - scale.fraction(tick) * rects[0].height), size: 9,
                 weight: tick == 0 ? .bold : .regular, color: .white.withAlphaComponent(tick == 0 ? 0.9 : 0.6), anchor: .center)
        }
    }

    private func drawLevels(_ column: NSRect, type: ChannelMeterType, levels: ChannelLevels) {
        let bars: [(level: Double, mark: Double)]
        switch type {
        case .peak:
            bars = [(levels.peak.left, levels.peakHold.left), (levels.peak.right, levels.peakHold.right)]
        case .rms:
            bars = [(levels.rms.left, ChannelLevels.floor), (levels.rms.right, ChannelLevels.floor)]
        case .vu:
            bars = [(levels.vu.left, ChannelLevels.floor), (levels.vu.right, ChannelLevels.floor)]
        case .loudness:
            bars = [(levels.momentary, levels.shortTerm)]
        }
        let scale = Self.scale(of: type)
        let rects = Self.barRects(in: column, type: type)
        let bands: [(from: CGFloat, to: CGFloat, color: NSColor)] = [
            (0, scale.fraction(scale.yellow), .systemGreen),
            (scale.fraction(scale.yellow), scale.fraction(scale.red), .systemYellow),
            (scale.fraction(scale.red), 1, .systemRed)
        ]
        for (rect, bar) in zip(rects, bars) {
            let level = scale.fraction(bar.level)
            for band in bands where level > band.from {
                band.color.setFill()
                let upper = min(level, band.to)
                NSRect(x: rect.minX, y: rect.maxY - upper * rect.height,
                       width: rect.width, height: (upper - band.from) * rect.height).fill()
            }
            NSColor.black.withAlphaComponent(0.55).setFill()
            for tick in scale.ticks {
                NSRect(x: rect.minX, y: rect.maxY - scale.fraction(tick) * rect.height, width: rect.width, height: 1)
                    .fill(using: .sourceOver)
            }
            let mark = scale.fraction(bar.mark)
            if mark > 0 {
                NSColor.white.withAlphaComponent(0.9).setFill()
                NSRect(x: rect.minX, y: rect.maxY - mark * rect.height - 1, width: rect.width, height: 2).fill()
            }
        }
        let unit = type == .vu ? "VU" : (type == .loudness ? "LUFS" : "dBFS")
        drawValues(column, y: rects[0].maxY + 6, type: type, levels: levels, unit: unit)
    }

    private func drawValues(_ column: NSRect, y: CGFloat, type: ChannelMeterType, levels: ChannelLevels, unit: String) {
        if type == .loudness {
            // The bar is momentary, the white line short-term.
            for (row, item) in [("M", levels.momentary), ("S", levels.shortTerm), ("I", levels.integrated)].enumerated() {
                let rowY = y + 6 + CGFloat(row) * 13
                text(item.0, at: NSPoint(x: column.minX + 12, y: rowY), size: 9, weight: .bold,
                     color: .white.withAlphaComponent(0.55), anchor: .left)
                text(Self.decibels(item.1), at: NSPoint(x: column.minX + 58, y: rowY), size: 11, weight: .semibold,
                     color: .white, anchor: .right)
            }
            text(unit, at: NSPoint(x: column.maxX - 6, y: y + 32), size: 8, color: .white.withAlphaComponent(0.5), anchor: .right)
            return
        }
        let maximum = type == .peak ? levels.peakMax : (type == .vu ? levels.vuMax : levels.rmsMax)
        let isOver = type == .peak && maximum >= 0
        text("MAX", at: NSPoint(x: column.midX, y: y + 6), size: 8, weight: .bold, color: .white.withAlphaComponent(0.55), anchor: .center)
        text(Self.decibels(maximum, signed: type == .vu), at: NSPoint(x: column.midX, y: y + 20), size: 15, weight: .bold,
             color: isOver ? .systemRed : .white, anchor: .center)
        text(unit, at: NSPoint(x: column.midX, y: y + 34), size: 8, color: .white.withAlphaComponent(0.5), anchor: .center)
    }

    private static func decibels(_ level: Double, signed: Bool = false) -> String {
        guard level > -90 else { return "-∞" }
        return String(format: signed ? "%+.1f" : "%.1f", level)
    }

    // MARK: Text

    private enum Anchor { case topLeft, left, center, right }

    private func attributed(_ string: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor) -> NSAttributedString {
        NSAttributedString(string: string, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight),
            .foregroundColor: color
        ])
    }

    private func text(_ string: String, at point: NSPoint, size: CGFloat, weight: NSFont.Weight = .regular,
                      color: NSColor, anchor: Anchor = .topLeft) {
        let string = attributed(string, size: size, weight: weight, color: color)
        let extent = string.size()
        switch anchor {
        case .topLeft: string.draw(at: point)
        case .left: string.draw(at: NSPoint(x: point.x, y: point.y - extent.height / 2))
        case .center: string.draw(at: NSPoint(x: point.x - extent.width / 2, y: point.y - extent.height / 2))
        case .right: string.draw(at: NSPoint(x: point.x - extent.width, y: point.y - extent.height / 2))
        }
    }
}
