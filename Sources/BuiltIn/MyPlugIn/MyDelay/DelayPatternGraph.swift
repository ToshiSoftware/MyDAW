import SwiftUI
#if canImport(MyPlugInCore)
import MyPlugInCore
#endif

/// One echo of a short full-scale sound, before MIX.
struct DelayEcho: Equatable {
    /// The input it comes from: one side, or L+R (a sound in the centre).
    enum Source { case left, right, both }

    let time: Double
    let source: Source
    /// Its level on each output, 0 to 1.
    let left: Double
    let right: Double
}

/// The echoes DelayKernel makes, worked out from the settings.
enum DelayPattern {
    static let floor = -48.0

    /// The echoes up to `end` seconds that are louder than `floor`.
    static func echoes(mode: DelayMode, time: Double, feedback: Double, width: Double, end: Double) -> [DelayEcho] {
        // WIDTH moves this much of each echo to the other side.
        let near = (1 + width) / 2, far = (1 - width) / 2
        if mode == .doubler {
            return [DelayEcho(time: time, source: .both, left: near, right: far),
                    DelayEcho(time: time * DelayMode.doublerRightRatio, source: .both, left: far, right: near)]
                .filter { $0.time <= end }
        }
        var echoes: [DelayEcho] = []
        var level = 1.0
        var number = 1
        while Double(number) * time <= end, decibels(level) > floor {
            let now = Double(number) * time
            switch mode {
            case .mono:
                echoes.append(DelayEcho(time: now, source: .both, left: level, right: level))
            case .stereo:
                echoes.append(DelayEcho(time: now, source: .left, left: level * near, right: level * far))
                echoes.append(DelayEcho(time: now, source: .right, left: level * far, right: level * near))
            case .pingPong:
                let isLeft = number % 2 == 1
                echoes.append(DelayEcho(time: now, source: .both, left: level * (isLeft ? near : far),
                                        right: level * (isLeft ? far : near)))
            case .doubler:
                break
            }
            level *= feedback
            number += 1
        }
        return echoes
    }

    static func decibels(_ level: Double) -> Double {
        level > 0 ? max(20 * log10(level), floor) : floor
    }

    /// The time axis: the shortest round length with room for four echoes.
    static func span(time: Double) -> Double {
        let spans = [0.005, 0.01, 0.02, 0.05, 0.1, 0.2, 0.5, 1, 2, 5, 10, 20, 50]
        return spans.first { $0 >= time * 4.3 } ?? 50
    }
}

/// When the echoes come out of the left (upper lane) and the right (lower
/// lane) and how loud: bars in dB over time, the dry sound first.
struct DelayPatternGraph: View {
    let mode: DelayMode
    let time: Double
    let feedback: Double
    let width: Double
    let mix: Double

    private static let leftColor = Color(red: 0.45, green: 0.75, blue: 0.98)
    private static let rightColor = Color(red: 1, green: 0.62, blue: 0.3)
    private static let bothColor = Color(red: 0.45, green: 0.88, blue: 0.45)
    private static let labelColor = Color.white.opacity(0.45)
    private static let start: CGFloat = 20
    private static let header: CGFloat = 13
    private static let footer: CGFloat = 11
    private static let laneGap: CGFloat = 5

    var body: some View {
        Canvas { context, size in draw(in: context, size) }
    }

    private func draw(in context: GraphicsContext, _ size: CGSize) {
        context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(MyFXPalette.well))
        let span = DelayPattern.span(time: time)
        func x(_ seconds: Double) -> CGFloat {
            Self.start + CGFloat(seconds / span) * (size.width - Self.start - 4)
        }
        let laneHeight = (size.height - Self.header - Self.footer - Self.laneGap) / 2
        let bases = [Self.header + laneHeight, Self.header + 2 * laneHeight + Self.laneGap]

        for step in 1..<5 {
            let seconds = span * Double(step) / 5
            context.fill(Path(CGRect(x: x(seconds), y: Self.header, width: 1, height: bases[1] - Self.header)),
                         with: .color(.white.opacity(0.09)))
            let name = span <= 1 ? String(format: "%.3gms", seconds * 1_000) : String(format: "%.3gs", seconds)
            context.draw(text(name, 7, Self.labelColor), at: CGPoint(x: x(seconds), y: size.height - 1), anchor: .bottom)
        }
        for (name, base) in zip(["L", "R"], bases) {
            context.fill(Path(CGRect(x: 0, y: base, width: size.width, height: 1)), with: .color(.white.opacity(0.2)))
            context.draw(text(name, 9, .white.opacity(0.7)), at: CGPoint(x: 8, y: base - laneHeight / 2))
        }

        func bar(_ center: CGFloat, _ base: CGFloat, _ level: Double) -> CGRect {
            let height = laneHeight * CGFloat(1 - DelayPattern.decibels(level) / DelayPattern.floor)
            return CGRect(x: center - 2, y: base - height, width: 4, height: height)
        }
        // The dry sound: an outline when MIX leaves none of it.
        for base in bases {
            context.stroke(Path(bar(x(0), base, 1)), with: .color(.white.opacity(0.35)),
                           style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
            context.fill(Path(bar(x(0), base, 1 - mix)), with: .color(.white.opacity(0.9)))
        }
        for echo in DelayPattern.echoes(mode: mode, time: time, feedback: feedback, width: width, end: span) {
            // Both inputs' echoes come at the same time: side by side when
            // they share a lane.
            let shift: CGFloat = width < 1 ? 2.5 : 0
            let offset = echo.source == .left ? -shift : (echo.source == .right ? shift : 0)
            for (base, level) in zip(bases, [echo.left, echo.right]) {
                context.fill(Path(bar(x(echo.time) + offset, base, level * mix)), with: .color(color(echo.source)))
            }
        }

        // The delay times, and which input each color stands for.
        let name = DelayParameter.time.displayString(for: Float(time))
        let times = mode == .doubler
            ? "L \(name)   R " + DelayParameter.time.displayString(for: Float(time * DelayMode.doublerRightRatio))
            : "TIME \(name)"
        context.draw(text(times, 8, .white.opacity(0.75)), at: CGPoint(x: 4, y: 1), anchor: .topLeading)
        let legend = mode == .stereo
            ? text("■ L IN  ", 7.5, Self.leftColor) + text("■ R IN", 7.5, Self.rightColor)
            : text("■ L+R IN", 7.5, Self.bothColor)
        context.draw(legend, at: CGPoint(x: size.width - 4, y: 1), anchor: .topTrailing)
    }

    private func color(_ source: DelayEcho.Source) -> Color {
        switch source {
        case .left: return Self.leftColor
        case .right: return Self.rightColor
        case .both: return Self.bothColor
        }
    }

    private func text(_ string: String, _ size: CGFloat, _ color: Color) -> Text {
        Text(string).font(.system(size: size, weight: .semibold)).foregroundColor(color)
    }
}
