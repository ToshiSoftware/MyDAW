import AppKit
import SwiftUI
#if canImport(MyPlugInCore)
import MyPlugInCore
#endif

// The FILTER and WIDTH pictures under the decay graph, and the sideways
// dragging the three share.

// MARK: - Dragging

/// What a picture does to the parameters while it is dragged.
struct ReverbPictureEdits {
    let begin: (ReverbParameter) -> Void
    /// The fader travel (1 = the whole fader) moved since `begin`.
    let change: (ReverbParameter, Double) -> Void
    let end: (ReverbParameter) -> Void
    let reset: (ReverbParameter) -> Void

    static let none = ReverbPictureEdits(begin: { _ in }, change: { _, _ in }, end: { _ in }, reset: { _ in })
}

/// Dragging sideways moves the parameter found where the drag began; ⌘ is
/// fine, ⌥-click resets.
struct ReverbPictureDrag: ViewModifier {
    let edits: ReverbPictureEdits
    let parameter: (CGFloat) -> ReverbParameter
    /// Fader travel for each point dragged to the right.
    let travelPerPoint: (ReverbParameter) -> Double
    @State private var dragged: ReverbParameter?

    func body(content: Content) -> some View {
        content.contentShape(Rectangle()).gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { drag in
                    guard dragged != nil || drag.translation.width != 0 else { return }
                    let parameter = dragged ?? parameter(drag.startLocation.x)
                    if dragged == nil {
                        dragged = parameter
                        edits.begin(parameter)
                    }
                    let fine = NSEvent.modifierFlags.contains(.command) ? 0.15 : 1.0
                    edits.change(parameter, Double(drag.translation.width) * travelPerPoint(parameter) * fine)
                }
                .onEnded { drag in
                    if let dragged {
                        edits.end(dragged)
                    } else if NSEvent.modifierFlags.contains(.option) {
                        edits.reset(parameter(drag.startLocation.x))
                    }
                    dragged = nil
                }
        )
    }
}

// MARK: - FILTER

/// The filters' response, 20 Hz to 20 kHz, 0 to -30 dB.
struct ReverbFilterScale {
    static let topMargin: CGFloat = 13
    private static let floor = -30.0

    let size: CGSize

    func x(_ frequency: Double) -> CGFloat {
        size.width * CGFloat(log(frequency / 20) / log(1000))
    }

    func frequency(_ x: CGFloat) -> Double {
        20 * pow(1000, Double(x / size.width))
    }

    func y(_ decibels: Double) -> CGFloat {
        Self.topMargin + CGFloat(min(max(decibels / Self.floor, 0), 1)) * (size.height - Self.topMargin)
    }

    /// The kernel's 3rd-order Butterworth HPF and LPF; Thru adds nothing.
    static func decibels(at frequency: Double, highPass: Double, lowPass: Double) -> Double {
        var result = 0.0
        if !ReverbParameter.isHighPassThru(Float(highPass)) {
            result -= 10 * log10(1 + pow(highPass / frequency, 6))
        }
        if !ReverbParameter.isLowPassThru(Float(lowPass)) {
            result -= 10 * log10(1 + pow(frequency / lowPass, 6))
        }
        return result
    }

    /// The filter whose cutoff is nearer to `x`; Thru lies at the edge.
    func parameter(at x: CGFloat, highPass: Double, lowPass: Double) -> ReverbParameter {
        let high = self.x(max(highPass, 20)), low = min(self.x(lowPass), size.width)
        return x < (high + low) / 2 ? .hpf : .lpf
    }

    /// Makes the cutoff follow the pointer on the faders' tapers.
    func travelPerPoint(_ parameter: ReverbParameter) -> Double {
        let reference: Float = 500
        let octave = ReverbFaderTaper.fraction(for: parameter, value: reference * 2)
            - ReverbFaderTaper.fraction(for: parameter, value: reference)
        return octave / Double(x(Double(reference) * 2) - x(Double(reference)))
    }
}

struct ReverbFilterGraph: View {
    let highPass: Double
    let lowPass: Double
    let edits: ReverbPictureEdits

    var body: some View {
        GeometryReader { geometry in
            let scale = ReverbFilterScale(size: geometry.size)
            Canvas { context, size in
                draw(in: context, ReverbFilterScale(size: size))
            }
            .modifier(ReverbPictureDrag(
                edits: edits,
                parameter: { scale.parameter(at: $0, highPass: highPass, lowPass: lowPass) },
                travelPerPoint: scale.travelPerPoint
            ))
        }
    }

    private func draw(in context: GraphicsContext, _ scale: ReverbFilterScale) {
        let size = scale.size
        context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(MyFXPalette.well))
        for (frequency, name) in [(100.0, "100"), (1_000, "1k"), (10_000, "10k")] {
            let x = scale.x(frequency)
            var grid = Path()
            grid.move(to: CGPoint(x: x, y: 0))
            grid.addLine(to: CGPoint(x: x, y: size.height))
            context.stroke(grid, with: .color(.white.opacity(0.1)), lineWidth: 1)
            context.draw(Text(name).font(.system(size: 7, weight: .semibold)).foregroundColor(ReverbColors.label),
                         at: CGPoint(x: x + 2, y: size.height - 1), anchor: .bottomLeading)
        }
        func point(_ x: CGFloat) -> CGPoint {
            let decibels = ReverbFilterScale.decibels(at: scale.frequency(x), highPass: highPass, lowPass: lowPass)
            return CGPoint(x: x, y: scale.y(decibels))
        }
        var curve = Path()
        curve.addLines(stride(from: 0, through: size.width, by: 1).map(point))
        var area = curve
        area.addLine(to: CGPoint(x: size.width, y: size.height))
        area.addLine(to: CGPoint(x: 0, y: size.height))
        area.closeSubpath()
        context.fill(area, with: .color(ReverbColors.filter.opacity(0.18)))
        context.stroke(curve, with: .color(ReverbColors.filter), lineWidth: 1.6)
        // A dot at each cutoff in use.
        var cutoffs: [Double] = []
        if !ReverbParameter.isHighPassThru(Float(highPass)) { cutoffs.append(highPass) }
        if !ReverbParameter.isLowPassThru(Float(lowPass)) { cutoffs.append(lowPass) }
        for cutoff in cutoffs where cutoff <= 20_000 {
            let center = point(scale.x(cutoff))
            context.fill(Path(ellipseIn: CGRect(x: center.x - 2.5, y: center.y - 2.5, width: 5, height: 5)),
                         with: .color(.white.opacity(0.9)))
        }
        drawCutoffs(in: context, scale)
        context.draw(Text("FILTER").font(.system(size: 7.5, weight: .bold)).foregroundColor(ReverbColors.filter),
                     at: CGPoint(x: 4, y: 1), anchor: .topLeading)
    }

    /// Each cutoff in use, inside the curve beside its dot; LPF one line
    /// lower when the two would run into each other.
    private func drawCutoffs(in context: GraphicsContext, _ scale: ReverbFilterScale) {
        func label(_ parameter: ReverbParameter, _ value: Double) -> GraphicsContext.ResolvedText {
            context.resolve(Text(parameter.displayString(for: Float(value)))
                .font(.system(size: 8, weight: .semibold).monospacedDigit()).foregroundColor(.white.opacity(0.9)))
        }
        let top = ReverbFilterScale.topMargin + 9
        var highEnd: CGFloat = 0
        if !ReverbParameter.isHighPassThru(Float(highPass)) {
            let text = label(.hpf, highPass)
            let width = text.measure(in: scale.size).width
            let x = min(max(scale.x(highPass) + 5, 3), scale.size.width - width - 3)
            context.draw(text, at: CGPoint(x: x, y: top), anchor: .topLeading)
            highEnd = x + width
        }
        if !ReverbParameter.isLowPassThru(Float(lowPass)) {
            let text = label(.lpf, lowPass)
            let width = text.measure(in: scale.size).width
            let x = min(max(scale.x(lowPass) - 5, width + 3), scale.size.width - 3)
            context.draw(text, at: CGPoint(x: x, y: x - width < highEnd + 5 ? top + 11 : top), anchor: .topTrailing)
        }
    }
}

// MARK: - WIDTH

/// The reverb as a fan in front of the listener: a thin line in the middle
/// at 0 % (mono), from speaker to speaker at 100 %.
struct ReverbWidthPicture: View {
    /// 0 to 1.
    let width: Double
    let edits: ReverbPictureEdits

    /// Degrees to each side of straight ahead.
    static func halfAngle(_ width: Double) -> Double { 4 + 56 * min(max(width, 0), 1) }

    var body: some View {
        GeometryReader { geometry in
            Canvas { context, size in
                draw(in: context, size)
            }
            .modifier(ReverbPictureDrag(
                edits: edits,
                parameter: { _ in .width },
                travelPerPoint: { _ in 1 / Double(max(geometry.size.width, 1)) }
            ))
        }
    }

    private func draw(in context: GraphicsContext, _ size: CGSize) {
        context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(MyFXPalette.well))
        let listener = CGPoint(x: size.width / 2, y: size.height - 7)
        let radius = min(size.height - 22, size.width / 2 - 12)
        let half = Self.halfAngle(width)
        func arc(_ radius: CGFloat, from start: Path = Path()) -> Path {
            var path = start
            path.addArc(center: listener, radius: radius, startAngle: .degrees(-90 - half),
                        endAngle: .degrees(-90 + half), clockwise: false)
            return path
        }
        var fan = arc(radius, from: Path { $0.move(to: listener) })
        fan.closeSubpath()
        context.fill(fan, with: .color(ReverbColors.width.opacity(0.14)))
        for index in 0..<4 {
            context.stroke(arc(radius * (0.55 + 0.15 * CGFloat(index))),
                           with: .color(ReverbColors.width.opacity(0.9 - 0.18 * Double(index))),
                           style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
        }
        for (name, degrees) in [("L", -150.0), ("R", -30.0)] {
            let angle = degrees * .pi / 180
            context.draw(Text(name).font(.system(size: 9, weight: .bold)).foregroundColor(.white.opacity(0.7)),
                         at: CGPoint(x: listener.x + (radius + 10) * CGFloat(cos(angle)),
                                     y: listener.y + (radius + 10) * CGFloat(sin(angle))))
        }
        context.fill(Path(ellipseIn: CGRect(x: listener.x - 3.5, y: listener.y - 3.5, width: 7, height: 7)),
                     with: .color(.white.opacity(0.85)))
        context.draw(Text("WIDTH").font(.system(size: 7.5, weight: .bold)).foregroundColor(ReverbColors.width),
                     at: CGPoint(x: 4, y: 1), anchor: .topLeading)
    }
}
