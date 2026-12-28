import AudioToolbox
import SwiftUI
#if canImport(MyPlugInCore)
import MyPlugInCore
#endif

// MyOverDrive's editor, 300 x 424: header, channel name, IN/OUT meters,
// the pictures of the distortion, DRIVE, and CRUSH / FILTER / OUTPUT.
// Type names start with "OverDrive" because MyDAW compiles this file into
// its own module.

/// Knob travel (0 ... 1): logarithmic for frequencies, linear for the rest.
enum OverDriveTaper {
    static func fraction(_ parameter: OverDriveParameter, _ value: Float) -> Double {
        let low = Double(parameter.range.lowerBound)
        let high = Double(parameter.range.upperBound)
        let value = Double(parameter.clamped(value))
        if parameter.isLogarithmic { return log(value / low) / log(high / low) }
        return (value - low) / (high - low)
    }

    static func value(_ parameter: OverDriveParameter, _ fraction: Double) -> Float {
        let low = Double(parameter.range.lowerBound)
        let high = Double(parameter.range.upperBound)
        // The ends exactly: they switch the filters off.
        if fraction <= 0 { return parameter.range.lowerBound }
        if fraction >= 1 { return parameter.range.upperBound }
        let value = parameter.isLogarithmic ? low * pow(high / low, fraction) : low + fraction * (high - low)
        return parameter.clamped(Float(value))
    }
}

struct OverDriveEditorView: View {
    @ObservedObject var model: MyFXEditorModel
    @ObservedObject var display: OverDriveDisplayModel

    var body: some View {
        VStack(spacing: 4) {
            header
            MyFXChannelLabel(name: model.channelName)
            meters
            graph
            driveSection
            HStack(spacing: 4) {
                crushSection
                filterSection
                outputSection
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .frame(minWidth: 300, maxWidth: .infinity, minHeight: 424, maxHeight: .infinity, alignment: .top)
        .background(MyFXPalette.background)
    }

    private func value(_ parameter: OverDriveParameter) -> Float {
        model.value(parameter.address)
    }

    private var isCrushing: Bool { value(.crushOn) >= 0.5 }

    // MARK: Header and meters

    private var header: some View {
        let softness = value(.softness)
        let type = softness < 0.5 ? "HARD CLIP" : softness > 99.5 ? "SOFT CLIP"
            : String(format: "CLIP: SOFT %.0f%%", softness)
        return HStack {
            Text("MyOverDrive")
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(.white.opacity(0.75))
            Spacer()
            MyFXSubtitle(type)
        }
        .padding(.horizontal, 2)
        .frame(height: 20)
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

    private var graph: some View {
        let gain = OverDriveParameter.gain
        let rate = Double(value(.crushRate))
        return MyFXStrip {
            OverDriveGraph(
                drive: pow(10, (display.level + Double(value(.gain) - value(.threshold))) / 20),
                softness: Double(value(.softness)) / 100,
                asymmetry: Double(value(.asymmetry)) / 100,
                bits: isCrushing ? Int(value(.crushBits)) : nil,
                rate: isCrushing && rate < display.sampleRate ? rate : nil,
                gain: Double(value(.gain)),
                onBegin: { model.set(gain.address, value(.gain), event: .touch) },
                onChange: { model.set(gain.address, gain.clamped(Float($0))) },
                onEnd: { model.set(gain.address, value(.gain), event: .release) },
                onReset: { model.setOnce(gain.address, gain.defaultValue) }
            )
            .frame(height: 116)
            .clipShape(RoundedRectangle(cornerRadius: 2))
            .padding(3)
            .help("Dashed: a sine after GAIN, as loud as the sound now. Solid: what comes out of the clipper and CRUSH. "
                  + "Drag up or down for GAIN")
        }
    }

    // MARK: Controls

    private var driveSection: some View {
        MyFXStrip {
            HStack(spacing: 0) {
                knob(.gain, OverDriveColors.shaped, diameter: 34)
                    .help("How hard the sound is driven into the clipper")
                knob(.threshold, OverDriveColors.ceiling, diameter: 34)
                    .help("The level it is clipped at")
                knob(.softness, OverDriveColors.shaped, diameter: 34)
                    .help("Clip type: HARD to SOFT")
                knob(.asymmetry, OverDriveColors.shaped, diameter: 34)
                    .help("Clips the lower half earlier: even harmonics, like a tube")
            }
            .padding(.vertical, 7)
        }
    }

    private var crushSection: some View {
        section {
            MyFXToggleButton("CRUSH", isOn: isCrushing, width: 46, help: "Bit crusher on/off") {
                model.setOnce(OverDriveParameter.crushOn.address, isCrushing ? 0 : 1)
            }
        } knobs: {
            Group {
                knob(.crushBits, OverDriveColors.crush)
                    .help("Bit depth: fewer bits, higher steps")
                knob(.crushRate, OverDriveColors.crush)
                    .help("Sample rate: lower, longer steps")
            }
            .opacity(isCrushing ? 1 : 0.5)
        }
    }

    private var filterSection: some View {
        section { heading("FILTER") } knobs: {
            knob(.lowCut, OverDriveColors.filter)
                .help("Takes lows away before the clipper")
            knob(.tone, OverDriveColors.filter)
                .help("Takes highs away after it")
        }
    }

    private var outputSection: some View {
        section { heading("OUTPUT") } knobs: {
            knob(.level, MyFXPalette.faderTint)
                .help("Level of the distorted sound, before MIX")
            knob(.mix, MyFXPalette.faderTint)
                .help("0 % the dry sound, 100 % the distorted one")
        }
    }

    private func section<Heading: View, Knobs: View>(@ViewBuilder heading: () -> Heading,
                                                     @ViewBuilder knobs: () -> Knobs) -> some View {
        MyFXStrip {
            VStack(spacing: 3) {
                heading()
                    .frame(height: 20)
                HStack(spacing: 0) { knobs() }
            }
            .padding(.top, 3)
            .padding(.bottom, 6)
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 8, weight: .bold))
            .foregroundColor(MyFXPalette.heading)
    }

    private func knob(_ parameter: OverDriveParameter, _ tint: Color, diameter: CGFloat = 28) -> some View {
        MyFXKnob(parameter, model: model, tint: tint, diameter: diameter,
                 fraction: { OverDriveTaper.fraction(parameter, $0) },
                 value: { OverDriveTaper.value(parameter, $0) })
    }
}
