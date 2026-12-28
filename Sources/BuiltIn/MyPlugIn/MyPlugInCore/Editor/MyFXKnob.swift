import AppKit
import SwiftUI

/// Name, a knob and its value (double-click to type). Vertical drag, ⌘ for
/// fine steps, ⌥-click for the default. MyChannelStrip's knob, in any size
/// and for any effect's parameters.
public struct MyFXKnob: View {
    let name: String
    let valueText: String
    let fraction: Double
    let tint: Color
    let diameter: CGFloat
    let onType: (String) -> Void
    let onBegin: () -> Void
    let onChange: (Double) -> Void
    let onEnd: () -> Void
    let onReset: () -> Void
    @State private var dragStart: Double?

    /// The knob for `parameter`, through `model`, telling the host when a
    /// gesture starts and ends. `fraction` is the knob's travel (0 ... 1)
    /// for a value, `value` the reverse.
    public init<Parameter: MyFXParameter>(_ parameter: Parameter, model: MyFXEditorModel, tint: Color,
                                          diameter: CGFloat = 28,
                                          fraction: (Float) -> Double, value: @escaping (Double) -> Float) {
        let address = parameter.address
        let current = model.value(address)
        name = parameter.displayName
        valueText = parameter.displayString(for: current)
        self.fraction = min(max(fraction(current), 0), 1)
        self.tint = tint
        self.diameter = diameter
        onType = { text in
            if let typed = parameter.value(fromDisplayString: text) { model.setOnce(address, typed) }
        }
        onBegin = { model.set(address, model.value(address), event: .touch) }
        onChange = { model.set(address, value($0)) }
        onEnd = { model.set(address, model.value(address), event: .release) }
        onReset = { model.setOnce(address, parameter.defaultValue) }
    }

    public var body: some View {
        VStack(spacing: 2) {
            Text(name)
                .font(.system(size: 8, weight: .bold))
                .foregroundColor(MyFXPalette.heading)
                .lineLimit(1)
                .fixedSize()
                .frame(height: 9)
            dial
                .frame(width: diameter, height: diameter)
                .contentShape(Rectangle().inset(by: -4))
                .gesture(drag)
                .simultaneousGesture(TapGesture().modifiers(.option).onEnded(onReset))
                .help("Drag; ⌘-drag for fine steps; ⌥-click for the default")
            MyFXEditableValue(text: valueText, onCommit: onType)
                .frame(height: 12)
        }
        .frame(maxWidth: .infinity)
    }

    private var dial: some View {
        ZStack {
            Circle()
                .fill(LinearGradient(colors: [Color(white: 0.26), Color(white: 0.1)],
                                     startPoint: .top, endPoint: .bottom))
                .padding(4)
            Circle()
                .trim(from: 0, to: 0.75)
                .stroke(MyFXPalette.well, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(135))
            Circle()
                .trim(from: 0, to: 0.75 * fraction)
                .stroke(tint, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(135))
            Capsule()
                .fill(Color.white.opacity(0.9))
                .frame(width: 2, height: diameter * 0.28)
                .offset(y: -diameter * 0.2)
                .rotationEffect(.degrees(-135 + 270 * fraction))
        }
        .padding(1.5)
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { drag in
                guard dragStart != nil || drag.translation.height != 0 else { return }
                if dragStart == nil {
                    dragStart = fraction
                    onBegin()
                }
                let fine = NSEvent.modifierFlags.contains(.command) ? 0.15 : 1.0
                onChange(min(1, max(0, (dragStart ?? fraction) - Double(drag.translation.height) / 140 * fine)))
            }
            .onEnded { _ in
                if dragStart != nil { onEnd() }
                dragStart = nil
            }
    }
}
