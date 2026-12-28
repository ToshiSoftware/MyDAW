import AppKit
import SwiftUI
#if canImport(MyPlugInCore)
import MyPlugInCore
#endif

enum OverDriveColors {
    static let shaped = Color(red: 1, green: 0.62, blue: 0.2)
    static let lost = Color(red: 0.95, green: 0.32, blue: 0.3)
    static let ceiling = Color(red: 0.95, green: 0.32, blue: 0.3)
    static let slight = Color(red: 0.98, green: 0.82, blue: 0.2)
    static let crush = Color(red: 0.45, green: 0.75, blue: 0.98)
    static let filter = Color(red: 0.45, green: 0.88, blue: 0.45)
}

/// The sound of the clip and crush settings as pictures: the curve from
/// input to output, and a 250 Hz sine before (dashed) and after. Levels
/// are relative to THRESH, whose line stays where it is: more GAIN or less
/// THRESH makes the dashed sine larger, and what passes the line is lost.
/// Uses the kernel's own shaper and quantizer.
struct OverDriveGraph: View {
    static let frequency = 250.0
    static let cycles = 2.0
    /// Height of the THRESH line, of the half above the middle.
    static let ceilingHeight = 0.75
    /// Input range of the curve, in ceilings.
    static let curveRange = 2.0
    private static let curveShare = 0.36

    /// Peak of the sine after GAIN, in ceilings.
    let drive: Double
    let softness: Double
    let asymmetry: Double
    /// Nil while CRUSH is off.
    let bits: Int?
    /// Hz; nil holds nothing.
    let rate: Double?
    let gain: Double
    let onBegin: () -> Void
    let onChange: (Double) -> Void
    let onEnd: () -> Void
    let onReset: () -> Void
    @State private var dragStart: Double?

    var body: some View {
        Canvas { context, size in
            draw(in: context, size: size)
        }
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { drag in
                    guard dragStart != nil || drag.translation.height != 0 else { return }
                    if dragStart == nil {
                        dragStart = gain
                        onBegin()
                    }
                    let fine = NSEvent.modifierFlags.contains(.command) ? 0.15 : 1.0
                    onChange((dragStart ?? gain) - Double(drag.translation.height) * 0.25 * fine)
                }
                .onEnded { _ in
                    if dragStart != nil { onEnd() }
                    dragStart = nil
                }
        )
        .simultaneousGesture(TapGesture().modifiers(.option).onEnded(onReset))
    }

    // MARK: Signal

    /// Clip and bit depth, in ceilings.
    func shaped(_ x: Double) -> Double {
        let shaper = OverDriveShaper(ceiling: 1, softness: Float(softness), asymmetry: Float(asymmetry))
        let clipped = shaper(Float(x))
        guard let bits else { return Double(clipped) }
        return Double(OverDriveQuantizer(bits: bits)(clipped, ceiling: 1))
    }

    /// The sine before the clipper at `time` (seconds).
    func sine(at time: Double) -> Double {
        drive * sin(2 * .pi * Self.frequency * time)
    }

    /// The sine after clip and crush: RATE holds the last sample taken.
    func output(at time: Double) -> Double {
        guard let rate else { return shaped(sine(at: time)) }
        return shaped(sine(at: ((time * rate + 1e-9).rounded(.down)) / rate))
    }

    static func color(of drive: Double, output: Double) -> Color {
        guard drive > 0, output > 0 else { return .white }
        let lost = 20 * log10(drive / output)
        return lost < 0.5 ? .white : lost < 3 ? OverDriveColors.slight : OverDriveColors.shaped
    }

    // MARK: Drawing

    private func draw(in context: GraphicsContext, size: CGSize) {
        let curveArea = CGRect(x: 0, y: 0, width: (size.width * Self.curveShare).rounded(), height: size.height)
        let waveArea = CGRect(x: curveArea.maxX + 3, y: 0, width: size.width - curveArea.maxX - 3, height: size.height)
        for area in [curveArea, waveArea] {
            context.fill(Path(area), with: .color(MyFXPalette.well))
            var layer = context
            layer.clip(to: Path(area))
            drawLines(in: layer, area)
        }
        var curve = context
        curve.clip(to: Path(curveArea))
        drawCurve(in: curve, curveArea)
        var wave = context
        wave.clip(to: Path(waveArea))
        drawWave(in: wave, waveArea)
    }

    private func y(_ value: Double, _ area: CGRect) -> CGFloat {
        area.midY - CGFloat(value * Self.ceilingHeight) * area.height / 2
    }

    private func drawLines(in context: GraphicsContext, _ area: CGRect) {
        func line(_ value: Double) -> Path {
            Path { path in
                path.move(to: CGPoint(x: area.minX, y: y(value, area)))
                path.addLine(to: CGPoint(x: area.maxX, y: y(value, area)))
            }
        }
        context.stroke(line(0), with: .color(.white.opacity(0.15)), lineWidth: 1)
        let negative = 1 - Double(OverDriveShaper.deepestAsymmetry) * asymmetry
        for value in [1, -negative] {
            context.stroke(line(value), with: .color(OverDriveColors.ceiling.opacity(0.6)),
                           style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
        }
    }

    private func drawCurve(in context: GraphicsContext, _ area: CGRect) {
        func x(_ value: Double) -> CGFloat { area.midX + CGFloat(value / Self.curveRange) * area.width / 2 }
        var axis = Path()
        axis.move(to: CGPoint(x: area.midX, y: area.minY))
        axis.addLine(to: CGPoint(x: area.midX, y: area.maxY))
        context.stroke(axis, with: .color(.white.opacity(0.15)), lineWidth: 1)
        var line = Path()
        let points = Int(area.width * 2)
        line.addLines((0...points).map { index in
            let input = (Double(index) / Double(points) * 2 - 1) * Self.curveRange
            return CGPoint(x: x(input), y: y(shaped(input), area))
        })
        context.stroke(line, with: .color(OverDriveColors.shaped), lineWidth: 1.6)

        // The peak now; at the edge when it is beyond the curve.
        let output = shaped(drive)
        let mark = CGPoint(x: min(x(drive), area.maxX - 5), y: y(output, area))
        let ring = Path(ellipseIn: CGRect(x: mark.x - 4, y: mark.y - 4, width: 8, height: 8))
        context.stroke(ring, with: .color(Self.color(of: drive, output: output)), lineWidth: 2)
    }

    private func drawWave(in context: GraphicsContext, _ area: CGRect) {
        let seconds = Self.cycles / Self.frequency
        let points = Int(area.width * 3)
        var before = [CGPoint]()
        var after = [CGPoint]()
        for index in 0...points {
            let position = Double(index) / Double(points)
            let x = area.minX + CGFloat(position) * area.width
            before.append(CGPoint(x: x, y: y(sine(at: position * seconds), area)))
            after.append(CGPoint(x: x, y: y(output(at: position * seconds), area)))
        }
        var lost = Path()
        lost.addLines(before + after.reversed())
        lost.closeSubpath()
        context.fill(lost, with: .color(OverDriveColors.lost.opacity(0.22)))
        var dashed = Path()
        dashed.addLines(before)
        context.stroke(dashed, with: .color(.white.opacity(0.55)), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
        var solid = Path()
        solid.addLines(after)
        context.stroke(solid, with: .color(OverDriveColors.shaped), lineWidth: 1.8)
    }
}
