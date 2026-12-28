import AppKit
import SwiftUI
#if canImport(MyPlugInCore)
import MyPlugInCore
#endif

enum ExpanderColors {
    static let curve = Color(red: 0.45, green: 0.75, blue: 0.98)
    static let open = Color(red: 0.35, green: 0.85, blue: 0.45)
    static let between = Color(red: 0.98, green: 0.82, blue: 0.2)
    static let closed = Color(red: 0.95, green: 0.32, blue: 0.3)
}

/// The curve, input across and output up, -96 to 0 dB. The upper corner
/// moves THRESH (sideways), the lower one RATIO and RANGE (it follows the
/// pointer). ⌘ for fine steps, ⌥-click a corner for its defaults. The ring
/// is the input level now: green open, yellow between, red closed.
struct ExpanderGraph: View {
    static let lowest = -96.0
    private static let grid = [-72.0, -48, -24]
    /// The lower corner stays this far inside the graph so it can be grabbed.
    private static let margin = 3.0

    enum Corner {
        case threshold
        case floor
    }

    let curve: ExpanderCurve
    let level: Double
    let onBegin: (Corner) -> Void
    /// THRESH, or RATIO and RANGE.
    let onThreshold: (Double) -> Void
    let onFloor: (_ ratio: Double, _ range: Double) -> Void
    let onEnd: (Corner) -> Void
    let onReset: (Corner) -> Void

    private struct Drag {
        var corner: Corner
        var level: Double
        var output: Double
        var hasMoved = false
    }
    @State private var drag: Drag?

    var body: some View {
        GeometryReader { geometry in
            Canvas { context, size in
                draw(in: context, size: size)
            }
            .contentShape(Rectangle())
            .gesture(gesture(geometry.size))
        }
    }

    // MARK: Geometry

    static func point(_ level: Double, _ output: Double, _ size: CGSize) -> CGPoint {
        CGPoint(x: size.width * CGFloat(1 - level / lowest), y: size.height * CGFloat(output / lowest))
    }

    /// Where the lower corner is drawn: on the curve, moved inside when it
    /// lies beyond the graph.
    static func floorCorner(_ curve: ExpanderCurve) -> (level: Double, output: Double) {
        let bottom = lowest + margin
        guard let floor = curve.floorLevel else {
            let level = max(curve.threshold - 24, bottom)
            return (level, curve.output(at: level))
        }
        var level = max(floor, bottom)
        if curve.output(at: level) < bottom {
            // On the steep part, where it leaves the graph.
            level = min(curve.threshold, curve.threshold + (bottom - curve.threshold) / curve.ratio)
        }
        return (level, max(curve.output(at: level), bottom))
    }

    static func corner(at location: CGPoint, _ curve: ExpanderCurve, _ size: CGSize) -> Corner {
        let floor = floorCorner(curve)
        let toFloor = distance(location, point(floor.level, floor.output, size))
        let toThreshold = distance(location, point(curve.threshold, curve.threshold, size))
        return toFloor < toThreshold ? .floor : .threshold
    }

    private static func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        hypot(a.x - b.x, a.y - b.y)
    }

    // MARK: Mouse

    private func gesture(_ size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { event in
                if drag == nil {
                    let corner = Self.corner(at: event.startLocation, curve, size)
                    let start = corner == .threshold ? (level: curve.threshold, output: curve.threshold)
                                                     : Self.floorCorner(curve)
                    drag = Drag(corner: corner, level: start.level, output: start.output)
                }
                guard var current = drag, current.hasMoved || event.translation != .zero else { return }
                if !current.hasMoved {
                    current.hasMoved = true
                    drag = current
                    onBegin(current.corner)
                }
                let fine = NSEvent.modifierFlags.contains(.command) ? 0.15 : 1.0
                let level = current.level - Double(event.translation.width / size.width) * Self.lowest * fine
                let output = current.output + Double(event.translation.height / size.height) * Self.lowest * fine
                switch current.corner {
                case .threshold:
                    onThreshold(level)
                case .floor:
                    let level = min(max(level, Self.lowest), curve.threshold - 0.5)
                    // At the bottom edge: all the way down.
                    let bottomed = output <= Self.lowest + Self.margin
                    let settings = ExpanderCurve.settings(cornerAt: level, output: bottomed ? level - 80 : output,
                                                          threshold: curve.threshold)
                    onFloor(settings.ratio, settings.range)
                }
            }
            .onEnded { event in
                if let drag, drag.hasMoved {
                    onEnd(drag.corner)
                } else if NSEvent.modifierFlags.contains(.option) {
                    onReset(Self.corner(at: event.startLocation, curve, size))
                }
                drag = nil
            }
    }

    // MARK: Drawing

    private func draw(in context: GraphicsContext, size: CGSize) {
        context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(MyFXPalette.well))
        for decibels in Self.grid {
            let corner = Self.point(decibels, decibels, size)
            var lines = Path()
            lines.move(to: CGPoint(x: corner.x, y: 0))
            lines.addLine(to: CGPoint(x: corner.x, y: size.height))
            lines.move(to: CGPoint(x: 0, y: corner.y))
            lines.addLine(to: CGPoint(x: size.width, y: corner.y))
            context.stroke(lines, with: .color(.white.opacity(0.1)), lineWidth: 1)
            let label = Text("\(Int(decibels))").font(.system(size: 7)).foregroundColor(.white.opacity(0.4))
            context.draw(label, at: CGPoint(x: 3, y: corner.y - 1), anchor: .bottomLeading)
            context.draw(label, at: CGPoint(x: corner.x + 2, y: size.height - 2), anchor: .bottomLeading)
        }
        var unity = Path()
        unity.move(to: Self.point(Self.lowest, Self.lowest, size))
        unity.addLine(to: Self.point(0, 0, size))
        context.stroke(unity, with: .color(.white.opacity(0.16)), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))

        // Straight between the corners.
        var levels = [Self.lowest, curve.threshold, 0]
        if let floor = curve.floorLevel, floor > Self.lowest { levels.insert(floor, at: 1) }
        var line = Path()
        line.addLines(levels.map { Self.point($0, curve.output(at: $0), size) })
        context.stroke(line, with: .color(ExpanderColors.curve), lineWidth: 1.8)

        let floor = Self.floorCorner(curve)
        for corner in [Self.point(curve.threshold, curve.threshold, size), Self.point(floor.level, floor.output, size)] {
            let dot = Path(ellipseIn: CGRect(x: corner.x - 4, y: corner.y - 4, width: 8, height: 8))
            context.fill(dot, with: .color(ExpanderColors.curve))
            context.stroke(dot, with: .color(.black.opacity(0.6)), lineWidth: 1)
        }

        guard level > Self.lowest else { return }
        let input = min(level, 0)
        let mark = Self.point(input, max(curve.output(at: input), Self.lowest + 2), size)
        let ring = Path(ellipseIn: CGRect(x: mark.x - 5, y: mark.y - 5, width: 10, height: 10))
        context.stroke(ring, with: .color(Self.color(of: level, curve)), lineWidth: 2.2)
    }

    static func color(of level: Double, _ curve: ExpanderCurve) -> Color {
        if level >= curve.threshold { return ExpanderColors.open }
        return curve.gain(at: level) <= curve.range ? ExpanderColors.closed : ExpanderColors.between
    }
}

/// How far the sound is turned down now: 0 at the top to -80 dB.
struct ExpanderReductionMeter: View {
    let reduction: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .top) {
                RoundedRectangle(cornerRadius: 1.5).fill(MyFXPalette.well)
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(ExpanderColors.closed)
                    .frame(height: geometry.size.height * CGFloat(min(max(-reduction / 80, 0), 1)))
            }
        }
        .help("How far the sound is turned down now (0 to -80 dB)")
    }
}
