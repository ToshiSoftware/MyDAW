import SwiftUI
#if canImport(MyPlugInCore)
import MyPlugInCore
#endif

enum ReverbColors {
    static let tail = Color(red: 0.45, green: 0.75, blue: 0.98)
    static let preDelay = Color(red: 0.98, green: 0.82, blue: 0.2)
    static let filter = Color(red: 0.45, green: 0.88, blue: 0.45)
    static let width = Color(red: 0.78, green: 0.55, blue: 1)
    static let label = Color.white.opacity(0.45)
}

/// Where things are in the decay graph. The dry sound stays at the left;
/// PD moves the whole reverb away from it, on a scale of its own (square
/// law, 0 to 1 s), as 20 ms could not be seen next to seconds. The tail is
/// linear in seconds, on the shortest scale that holds RT, and keeps its
/// shape while PD moves it.
struct ReverbDecayScale: Equatable {
    static let floor = -60.0
    static let spans = [0.25, 0.5, 1, 2.5, 5, 10, 25, 60]
    private static let preDelayShare: CGFloat = 0.3
    static let dryX: CGFloat = 8
    static let topMargin: CGFloat = 16
    static let bottomMargin: CGFloat = 12

    let size: CGSize
    let preDelay: Double
    /// Seconds that fit right of the reverb's start at a PD of 1 s.
    let span: Double

    init(size: CGSize, reverbTime: Double, preDelay: Double) {
        self.size = size
        self.preDelay = preDelay
        span = Self.spans.first { reverbTime <= $0 * 0.95 } ?? 65
    }

    /// The reverb's start at a PD of 1 s; drags left of it move PD.
    var lastStart: CGFloat { (size.width * Self.preDelayShare).rounded() }

    /// Where the reverb starts.
    var start: CGFloat {
        Self.dryX + CGFloat(min(max(preDelay, 0), 1).squareRoot()) * (lastStart - Self.dryX)
    }

    var pointsPerSecond: CGFloat { (size.width - lastStart) / CGFloat(span) }

    /// `seconds` after the reverb starts.
    func x(_ seconds: Double) -> CGFloat {
        start + CGFloat(seconds) * pointsPerSecond
    }

    func y(_ decibels: Double) -> CGFloat {
        let bottom = size.height - Self.bottomMargin
        return Self.topMargin + CGFloat(min(max(decibels / Self.floor, 0), 1)) * (bottom - Self.topMargin)
    }

    /// Round steps after the reverb's start, up to the right edge.
    var ticks: [Double] {
        let step = span == 65 ? 15 : span / 5
        return stride(from: step, to: Double((size.width - 10 - start) / pointsPerSecond), by: step).map { $0 }
    }

    /// Level of the tail `seconds` after it starts: 60 dB down after RT.
    static func level(at seconds: Double, reverbTime: Double, wet: Double) -> Double {
        wet + floor * seconds / reverbTime
    }

    /// A share of the mix in dB (0 % = nothing).
    static func decibels(_ share: Double) -> Double {
        share > 0 ? max(20 * log10(share), floor) : floor
    }
}

/// The dry sound, the gap of PD, and the tail falling 60 dB in RT; MIX sets
/// their heights. Dragging sideways moves PD in the left part, else RT.
struct ReverbDecayGraph: View {
    let reverbTime: Double
    let preDelay: Double
    let mix: Double
    let edits: ReverbPictureEdits

    var body: some View {
        GeometryReader { geometry in
            let scale = ReverbDecayScale(size: geometry.size, reverbTime: reverbTime, preDelay: preDelay)
            Canvas { context, size in
                draw(in: context, ReverbDecayScale(size: size, reverbTime: reverbTime, preDelay: preDelay))
            }
            .modifier(ReverbPictureDrag(
                edits: edits,
                parameter: { $0 < scale.lastStart ? .preDelay : .rt },
                // PD: the reverb follows the pointer (same square law).
                travelPerPoint: { parameter in
                    parameter == .preDelay
                        ? 1 / Double(max(scale.lastStart - ReverbDecayScale.dryX, 1))
                        : 1 / Double(max(scale.size.width, 1))
                }
            ))
        }
    }

    // MARK: Drawing

    private func draw(in context: GraphicsContext, _ scale: ReverbDecayScale) {
        let size = scale.size
        let bottom = scale.y(ReverbDecayScale.floor)
        context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(MyFXPalette.well))
        for decibels in [-20.0, -40, -60] {
            context.stroke(line(CGPoint(x: 0, y: scale.y(decibels)), CGPoint(x: size.width, y: scale.y(decibels))),
                           with: .color(.white.opacity(0.1)), lineWidth: 1)
            context.draw(text("\(Int(decibels))"), at: CGPoint(x: size.width - 2, y: scale.y(decibels) - 1),
                         anchor: .bottomTrailing)
        }
        for tick in scale.ticks {
            let x = scale.x(tick)
            context.stroke(line(CGPoint(x: x, y: ReverbDecayScale.topMargin), CGPoint(x: x, y: bottom)),
                           with: .color(.white.opacity(0.07)), lineWidth: 1)
            context.draw(text(String(format: tick < 1 && scale.span < 2 ? "%.2gs" : "%.3gs", tick)),
                         at: CGPoint(x: x, y: size.height - 1), anchor: .bottom)
        }

        // The tail: a filled slope with uneven bars, like a level display.
        let wet = ReverbDecayScale.decibels(mix)
        if mix > 0 {
            // Below full MIX the slope reaches the floor before RT.
            let crossing = reverbTime * (1 - wet / ReverbDecayScale.floor)
            var slope = Path()
            slope.addLines([CGPoint(x: scale.start, y: bottom), CGPoint(x: scale.start, y: scale.y(wet)),
                              CGPoint(x: scale.x(crossing), y: bottom)])
            slope.closeSubpath()
            context.fill(slope, with: .color(ReverbColors.tail.opacity(0.18)))
            var bars = Path()
            var noise: UInt32 = 7
            for x in stride(from: scale.start + 1.5, to: scale.x(crossing), by: 3) {
                noise = noise &* 1_664_525 &+ 1_013_904_223
                let dip = Double(noise >> 24) / 255 * 9
                let seconds = Double((x - scale.start) / scale.pointsPerSecond)
                let level = ReverbDecayScale.level(at: seconds, reverbTime: reverbTime, wet: wet) - dip
                if level > ReverbDecayScale.floor {
                    bars.move(to: CGPoint(x: x, y: bottom))
                    bars.addLine(to: CGPoint(x: x, y: scale.y(level)))
                }
            }
            context.stroke(bars, with: .color(ReverbColors.tail.opacity(0.5)), lineWidth: 1.5)
            context.stroke(line(CGPoint(x: scale.start, y: scale.y(wet)), CGPoint(x: scale.x(crossing), y: bottom)),
                           with: .color(ReverbColors.tail), lineWidth: 1.6)
        }

        // The dry sound: an outline when MIX leaves none of it.
        let dryX = ReverbDecayScale.dryX
        let dry = ReverbDecayScale.decibels(1 - mix)
        let outline = CGRect(x: dryX - 2, y: scale.y(0), width: 4, height: bottom - scale.y(0))
        context.stroke(Path(outline), with: .color(.white.opacity(0.35)), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
        if mix < 1 {
            context.fill(Path(CGRect(x: dryX - 2, y: scale.y(dry), width: 4, height: bottom - scale.y(dry))),
                         with: .color(.white.opacity(0.9)))
        }

        // PD between the two, RT where the tail has fallen 60 dB.
        let bracket = ReverbDecayScale.topMargin - 4
        context.stroke(line(CGPoint(x: scale.start, y: bracket - 3), CGPoint(x: scale.start, y: bottom)),
                       with: .color(ReverbColors.preDelay.opacity(0.5)), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
        context.stroke(line(CGPoint(x: dryX, y: bracket), CGPoint(x: scale.start, y: bracket)),
                       with: .color(ReverbColors.preDelay), lineWidth: 1.5)
        context.draw(text("PD " + ReverbParameter.preDelay.displayString(for: Float(preDelay)), ReverbColors.preDelay),
                     at: CGPoint(x: 4, y: 1), anchor: .topLeading)
        let endX = scale.x(reverbTime)
        context.stroke(line(CGPoint(x: scale.start, y: bracket), CGPoint(x: endX, y: bracket)),
                       with: .color(ReverbColors.tail), lineWidth: 1.5)
        context.stroke(line(CGPoint(x: endX, y: bracket - 3), CGPoint(x: endX, y: bottom)),
                       with: .color(ReverbColors.tail.opacity(0.5)), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
        context.draw(text("RT " + ReverbParameter.rt.displayString(for: Float(reverbTime)), ReverbColors.tail),
                     at: CGPoint(x: max(scale.start + 4, 60), y: 1), anchor: .topLeading)
    }

    private func line(_ from: CGPoint, _ to: CGPoint) -> Path {
        Path { path in
            path.move(to: from)
            path.addLine(to: to)
        }
    }

    private func text(_ string: String, _ color: Color = ReverbColors.label) -> Text {
        Text(string).font(.system(size: color == ReverbColors.label ? 7 : 8, weight: .semibold)).foregroundColor(color)
    }
}
