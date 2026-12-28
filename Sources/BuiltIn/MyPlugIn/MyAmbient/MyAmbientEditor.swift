import AppKit
import AudioToolbox
import SwiftUI
#if canImport(MyPlugInCore)
import MyPlugInCore
#endif

// MyAmbient's editor: header with the kind of room, channel name, IN/OUT
// meters, the room and its reflections, SIZE / MIC / ROOM as horizontal
// faders and four knobs. Type names start with "Ambient" because MyDAW
// compiles this file into its own module.

/// Travel of a fader or knob (0 ... 1): LOW CUT logarithmic, DECAY
/// logarithmic (100 % in the middle), the rest linear.
enum AmbientTaper {
    static func fraction(_ parameter: AmbientParameter, _ value: Float) -> Double {
        let low = Double(parameter.range.lowerBound), high = Double(parameter.range.upperBound)
        let value = Double(parameter.clamped(value))
        switch parameter {
        case .lowCut, .decay: return log(value / low) / log(high / low)
        default: return (value - low) / (high - low)
        }
    }

    static func value(_ parameter: AmbientParameter, _ fraction: Double) -> Float {
        let low = Double(parameter.range.lowerBound), high = Double(parameter.range.upperBound)
        let fraction = min(max(fraction, 0), 1)
        switch parameter {
        case .lowCut, .decay: return parameter.clamped(Float(low * pow(high / low, fraction)))
        default: return parameter.clamped(Float(low + fraction * (high - low)))
        }
    }
}

struct AmbientEditorView: View {
    static let height: CGFloat = 416

    @ObservedObject var model: MyFXEditorModel
    /// SIZE's travel when a drag in the room began.
    @State private var dragStart: Double?

    var body: some View {
        VStack(spacing: 4) {
            header
            MyFXChannelLabel(name: model.channelName)
            meters
            pictures
            faders
            knobs
        }
        .padding(.horizontal, 8)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .frame(minWidth: 300, maxWidth: .infinity, minHeight: Self.height, maxHeight: .infinity, alignment: .top)
        .background(MyFXPalette.background)
    }

    private func value(_ parameter: AmbientParameter) -> Float {
        model.value(parameter.address)
    }

    private var header: some View {
        HStack {
            Text("MyAmbient")
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(.white.opacity(0.75))
            Spacer()
            MyFXMenuPicker(options: AmbientType.allCases.map(\.displayName), selection: Int(value(.type))) { index in
                model.setOnce(AmbientParameter.type.address, Float(index))
            }
        }
        .padding(.horizontal, 2)
        .frame(height: 22)
    }

    private var meters: some View {
        MyFXStrip {
            VStack(spacing: 6) {
                MyFXMeterRow(label: "IN", state: model.input, showsClip: true) { model.input.clearPeaks() }
                MyFXMeterRow(label: "OUT", state: model.output, showsClip: true) { model.output.clearPeaks() }
                MyFXMeterTicks()
                    .frame(height: 9)
                    .padding(.leading, MyFXMeterRow.labelWidth + 6)
                    .padding(.trailing, MyFXMeterRow.readoutWidth + MyFXMeterRow.clipWidth + 12)
            }
            .padding(8)
        }
    }

    // MARK: Pictures

    private var pictures: some View {
        let settings = AmbientKernel.settings(value)
        return MyFXStrip {
            HStack(spacing: 3) {
                AmbientRoomPicture(type: settings.type, size: settings.size, mic: settings.mic)
                    .frame(width: 122)
                    .clipShape(RoundedRectangle(cornerRadius: 2))
                    .contentShape(Rectangle())
                    .gesture(sizeDrag)
                    .help("White: the source; orange: the microphone. Drag sideways for SIZE")
                AmbientReflectionGraph(
                    settings: settings,
                    level: AmbientParameter.room.isOff(value(.room)) ? 0 : pow(10, Double(value(.room)) / 20),
                    isRoomOnly: value(.roomOnly) >= 0.5
                )
                .clipShape(RoundedRectangle(cornerRadius: 2))
                .help("When the room's reflections come back on the left and right; white is the dry sound")
            }
            .padding(3)
        }
        .frame(height: 118)
    }

    private var sizeDrag: some Gesture {
        let parameter = AmbientParameter.size
        return DragGesture(minimumDistance: 0)
            .onChanged { drag in
                guard dragStart != nil || drag.translation.width != 0 else { return }
                if dragStart == nil {
                    dragStart = AmbientTaper.fraction(parameter, value(parameter))
                    model.set(parameter.address, value(parameter), event: .touch)
                }
                let fine = NSEvent.modifierFlags.contains(.command) ? 0.15 : 1.0
                model.set(parameter.address,
                          AmbientTaper.value(parameter, (dragStart ?? 0) + Double(drag.translation.width) / 122 * fine))
            }
            .onEnded { _ in
                if dragStart != nil {
                    model.set(parameter.address, value(parameter), event: .release)
                } else if NSEvent.modifierFlags.contains(.option) {
                    model.setOnce(parameter.address, parameter.defaultValue)
                }
                dragStart = nil
            }
    }

    // MARK: Controls

    private var faders: some View {
        MyFXStrip {
            VStack(spacing: 5) {
                row(.size, "Small", "Large", help: "The size of the room")
                row(.mic, "Close", "Far", help: "The microphone's distance from the source")
                HStack(spacing: 5) {
                    label(.room)
                    fader(.room)
                        .help("How much of the room is added; the dry sound stays as it is")
                    readout(.room, width: 48)
                    MyFXToggleButton(AmbientParameter.roomOnly.displayName, isOn: value(.roomOnly) >= 0.5, width: 66,
                                     help: "Hear only the room, without the dry sound") {
                        model.setOnce(AmbientParameter.roomOnly.address, value(.roomOnly) >= 0.5 ? 0 : 1)
                    }
                }
                .frame(height: 20)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 7)
        }
    }

    private func row(_ parameter: AmbientParameter, _ low: String, _ high: String, help: String) -> some View {
        HStack(spacing: 5) {
            label(parameter)
            end(low).frame(width: 28, alignment: .trailing)
            fader(parameter).help(help)
            end(high).frame(width: 28, alignment: .leading)
            readout(parameter, width: 28)
        }
        .frame(height: 18)
    }

    private func label(_ parameter: AmbientParameter) -> some View {
        Text(parameter.displayName)
            .font(.system(size: 8, weight: .bold))
            .foregroundColor(MyFXPalette.heading)
            .fixedSize()
            .frame(width: 28, alignment: .leading)
    }

    private func end(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 8.5, weight: .semibold))
            .foregroundColor(.white.opacity(0.7))
            .fixedSize()
    }

    private func readout(_ parameter: AmbientParameter, width: CGFloat) -> some View {
        MyFXEditableValue(text: parameter.displayString(for: value(parameter))) { text in
            if let typed = parameter.value(fromDisplayString: text) { model.setOnce(parameter.address, typed) }
        }
        .frame(width: width, height: 14)
        .background(RoundedRectangle(cornerRadius: 2).fill(MyFXPalette.well))
    }

    private func fader(_ parameter: AmbientParameter) -> some View {
        MyFXHorizontalFader(
            fraction: AmbientTaper.fraction(parameter, value(parameter)),
            mark: AmbientTaper.fraction(parameter, parameter.defaultValue),
            onBegin: { model.set(parameter.address, value(parameter), event: .touch) },
            onChange: { model.set(parameter.address, AmbientTaper.value(parameter, $0)) },
            onEnd: { model.set(parameter.address, value(parameter), event: .release) },
            onReset: { model.setOnce(parameter.address, parameter.defaultValue) }
        )
        .frame(height: 16)
    }

    private var knobs: some View {
        MyFXStrip {
            HStack(spacing: 0) {
                ForEach([AmbientParameter.decay, .tone, .lowCut, .width], id: \.self) { parameter in
                    MyFXKnob(parameter, model: model, tint: AmbientColors.reflections, diameter: 32,
                             fraction: { AmbientTaper.fraction(parameter, $0) },
                             value: { AmbientTaper.value(parameter, $0) })
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 8)
        }
    }
}
