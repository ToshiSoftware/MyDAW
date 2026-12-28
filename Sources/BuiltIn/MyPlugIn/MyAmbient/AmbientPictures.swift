import AppKit
import SwiftUI
#if canImport(MyPlugInCore)
import MyPlugInCore
#endif

enum AmbientColors {
    static let reflections = Color(red: 0.4, green: 0.86, blue: 0.8)
    static let label = Color.white.opacity(0.45)

    static func wall(_ type: AmbientType) -> Color {
        switch type {
        case .booth: return Color(red: 0.55, green: 0.5, blue: 0.72)
        case .studio: return Color(red: 0.6, green: 0.68, blue: 0.75)
        case .wood: return Color(red: 0.8, green: 0.55, blue: 0.32)
        case .stone: return Color(red: 0.72, green: 0.72, blue: 0.7)
        }
    }
}

// MARK: - Room

/// The room from above: SIZE sets its walls, MIC the distance between the
/// source and the microphone, the type the walls' look. A symbol, not to scale.
struct AmbientRoomPicture: View {
    let type: AmbientType
    /// 0 ... 1.
    let size: Double
    let mic: Double

    var body: some View {
        Canvas { context, area in draw(in: context, area) }
    }

    /// The floor, deeper than wide, lying on its side. The square root keeps
    /// a small room large enough to draw in.
    static func floor(size: Double, in area: CGSize) -> CGRect {
        let plan = AmbientRoom.floorPlan(size: size), largest = AmbientRoom.floorPlan(size: 1)
        let width = (area.width - 14) * CGFloat((plan.depth / largest.depth).squareRoot())
        let height = (area.height - 28) * CGFloat((plan.width / largest.width).squareRoot())
        return CGRect(x: (area.width - width) / 2, y: 15 + (area.height - 28 - height) / 2, width: width, height: height)
    }

    private func draw(in context: GraphicsContext, _ area: CGSize) {
        context.fill(Path(CGRect(origin: .zero, size: area)), with: .color(MyFXPalette.well))
        let floor = Self.floor(size: size, in: area)
        let wall = AmbientColors.wall(type)
        context.fill(Path(floor), with: .color(wall.opacity(0.14)))
        var inside = context
        inside.clip(to: Path(floor))
        drawFloor(in: inside, floor, wall)

        let source = CGPoint(x: floor.minX + floor.width * 0.24, y: floor.midY)
        let microphone = CGPoint(x: source.x + floor.width * CGFloat(0.16 + 0.42 * mic), y: floor.midY)
        // The direct sound, and the first reflections off three walls.
        var rays = Path()
        for bounce in [CGPoint(x: (source.x + microphone.x) / 2, y: floor.minY),
                       CGPoint(x: (source.x + microphone.x) / 2, y: floor.maxY),
                       CGPoint(x: floor.maxX, y: floor.midY - floor.height * 0.16)] {
            rays.move(to: source)
            rays.addLine(to: bounce)
            rays.addLine(to: microphone)
        }
        context.stroke(rays, with: .color(AmbientColors.reflections.opacity(0.65)), lineWidth: 1)
        var direct = Path()
        direct.move(to: source)
        direct.addLine(to: microphone)
        context.stroke(direct, with: .color(.white.opacity(0.85)), lineWidth: 1.4)
        context.stroke(Path(floor), with: .color(wall), lineWidth: type == .booth ? 4 : 2.5)

        context.fill(Path(ellipseIn: CGRect(x: source.x - 4, y: source.y - 4, width: 8, height: 8)), with: .color(.white))
        let dot = CGRect(x: microphone.x - 3.5, y: microphone.y - 3.5, width: 7, height: 7)
        context.fill(Path(ellipseIn: dot), with: .color(Color(red: 1, green: 0.62, blue: 0.3)))
        context.stroke(Path(ellipseIn: dot.insetBy(dx: -2, dy: -2)), with: .color(Color(red: 1, green: 0.62, blue: 0.3)), lineWidth: 1)

        let plan = AmbientRoom.floorPlan(size: size)
        context.draw(Text("ROOM").font(.system(size: 7.5, weight: .bold)).foregroundColor(AmbientColors.reflections),
                     at: CGPoint(x: 4, y: 1), anchor: .topLeading)
        context.draw(Text(String(format: "about %.0f x %.0f m", plan.width, plan.depth))
            .font(.system(size: 7.5, weight: .semibold)).foregroundColor(.white.opacity(0.7)),
                     at: CGPoint(x: area.width - 4, y: 1), anchor: .topTrailing)
    }

    /// Foam dots, a plain floor, boards, or blocks.
    private func drawFloor(in context: GraphicsContext, _ floor: CGRect, _ wall: Color) {
        var lines = Path()
        switch type {
        case .booth:
            for x in stride(from: floor.minX + 4, to: floor.maxX, by: 7) {
                for y in stride(from: floor.minY + 4, to: floor.maxY, by: 7) {
                    lines.addEllipse(in: CGRect(x: x - 0.7, y: y - 0.7, width: 1.4, height: 1.4))
                }
            }
        case .studio:
            break
        case .wood:
            for y in stride(from: floor.minY, to: floor.maxY, by: 6) {
                lines.move(to: CGPoint(x: floor.minX, y: y))
                lines.addLine(to: CGPoint(x: floor.maxX, y: y))
            }
        case .stone:
            for (row, y) in stride(from: floor.minY, to: floor.maxY, by: 9).enumerated() {
                lines.move(to: CGPoint(x: floor.minX, y: y))
                lines.addLine(to: CGPoint(x: floor.maxX, y: y))
                for x in stride(from: floor.minX + (row % 2 == 0 ? 0 : 8), to: floor.maxX, by: 16) {
                    lines.move(to: CGPoint(x: x, y: y))
                    lines.addLine(to: CGPoint(x: x, y: y + 9))
                }
            }
        }
        context.stroke(lines, with: .color(wall.opacity(0.35)), lineWidth: 0.8)
    }
}

// MARK: - Reflections

/// The reflections a short sound gets on each output (left above, right
/// below), at the times and levels the kernel plays them, and the tail
/// behind them. White is the dry sound, 0 dB at the top, -60 at the base.
struct AmbientReflectionGraph: View {
    let settings: AmbientRoom.Settings
    /// ROOM as a factor, 0 when off.
    let level: Double
    let isRoomOnly: Bool

    private static let start: CGFloat = 18
    private static let floor = -60.0

    /// Milliseconds across.
    static func span(last: Double) -> Double {
        [20.0, 30, 50, 75, 100, 150].first { $0 >= last * 1_200 } ?? 150
    }

    var body: some View {
        Canvas { context, area in draw(in: context, area) }
    }

    private func draw(in context: GraphicsContext, _ area: CGSize) {
        context.fill(Path(CGRect(origin: .zero, size: area)), with: .color(MyFXPalette.well))
        let room = AmbientRoom(settings, sampleRate: 48_000)
        let span = Self.span(last: room.last)
        let lane = (area.height - 13 - 11 - 5) / 2
        let bases = [13 + lane, 13 + 2 * lane + 5]
        func x(_ seconds: Double) -> CGFloat { Self.start + CGFloat(seconds * 1_000 / span) * (area.width - Self.start - 2) }
        func height(_ decibels: Double) -> CGFloat { lane * CGFloat(min(max(1 - decibels / Self.floor, 0), 1)) }

        for step in 1..<5 {
            let milliseconds = span * Double(step) / 5
            context.fill(Path(CGRect(x: x(milliseconds / 1_000), y: 13, width: 1, height: bases[1] - 13)),
                         with: .color(.white.opacity(0.09)))
            context.draw(text(String(format: "%.3g", milliseconds) + (step == 4 ? " ms" : ""), 7, AmbientColors.label),
                         at: CGPoint(x: x(milliseconds / 1_000), y: area.height - 1), anchor: .bottom)
        }
        let gain = level > 0 ? 20 * log10(level) : -200
        for (side, base) in bases.enumerated() {
            // The tail grows out of the reflections.
            var tail = Path()
            tail.move(to: CGPoint(x: x(room.first), y: base))
            for point in stride(from: x(room.first), through: area.width, by: 3) {
                let seconds = Double(point - Self.start) / Double(area.width - Self.start - 2) * span / 1_000
                let growth = 20 * log10(min(1, max(0.01, (seconds - room.first) / (room.last * 0.4))))
                tail.addLine(to: CGPoint(x: point, y: base - height(room.tailLevel(at: seconds) + growth + gain)))
            }
            tail.addLine(to: CGPoint(x: area.width, y: base))
            tail.closeSubpath()
            context.fill(tail, with: .color(AmbientColors.reflections.opacity(0.22)))
            for index in 0..<room.character.taps {
                let tap = room.tap(side: side, index)
                let tall = height(20 * log10(tap.gain) + gain)
                context.fill(Path(CGRect(x: x(tap.time) - 0.75, y: base - tall, width: 1.5, height: tall)),
                             with: .color(AmbientColors.reflections))
            }
            let dry = CGRect(x: Self.start - 3, y: base - lane, width: 3, height: lane)
            if isRoomOnly {
                context.stroke(Path(dry), with: .color(.white.opacity(0.35)), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
            } else {
                context.fill(Path(dry), with: .color(.white.opacity(0.9)))
            }
            context.fill(Path(CGRect(x: 0, y: base, width: area.width, height: 1)), with: .color(.white.opacity(0.2)))
            context.draw(text(side == 0 ? "L" : "R", 9, .white.opacity(0.7)), at: CGPoint(x: 7, y: base - lane / 2))
        }
        context.draw(text("REFLECTIONS", 7.5, AmbientColors.reflections), at: CGPoint(x: 4, y: 1), anchor: .topLeading)
        context.draw(text(String(format: "TAIL %.2f s", room.reverbTime), 7.5, .white.opacity(0.7)),
                     at: CGPoint(x: area.width - 4, y: 1), anchor: .topTrailing)
    }

    private func text(_ string: String, _ size: CGFloat, _ color: Color) -> Text {
        Text(string).font(.system(size: size, weight: .semibold)).foregroundColor(color)
    }
}
