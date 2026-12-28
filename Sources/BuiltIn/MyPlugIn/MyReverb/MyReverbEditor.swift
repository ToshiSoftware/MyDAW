import AudioToolbox
import SwiftUI
#if canImport(MyPlugInCore)
import MyPlugInCore
#endif

// MyReverb's editor, 300 x 609: the shared MyFX frame (meters, MyDAW mixer
// look) with its pictures and one fader per parameter. Type names start with "Reverb" because MyDAW
// compiles this file into its own module next to its mixer views.

// MARK: - Scales

/// Fader travel (0 = bottom, 1 = top) for each parameter, giving the useful
/// part of each range most of the travel.
enum ReverbFaderTaper {
    /// HPF: bottom 4 % is Thru, then 20 Hz to 1 kHz, logarithmic.
    private static let highPassThruZone = 0.04
    /// LPF: 200 Hz to 24 kHz, logarithmic; the top 3 % is Thru.
    private static let lowPassThruZone = 0.03

    static func fraction(for parameter: ReverbParameter, value: Float) -> Double {
        let value = Double(parameter.clamped(value))
        switch parameter {
        case .hpf:
            guard !ReverbParameter.isHighPassThru(Float(value)) else { return 0 }
            let span = 1 - highPassThruZone
            return highPassThruZone + span * max(0, log(max(value, 20) / 20) / log(50))
        case .lpf:
            guard !ReverbParameter.isLowPassThru(Float(value)) else { return 1 }
            return (1 - lowPassThruZone) * log(value / 200) / log(120)
        case .rt:
            return log(value / 0.1) / log(600)
        case .preDelay:
            return value.squareRoot()
        case .mix, .width:
            return value / 100
        }
    }

    static func value(for parameter: ReverbParameter, fraction: Double) -> Float {
        let fraction = min(max(fraction, 0), 1)
        let value: Double
        switch parameter {
        case .hpf:
            value = fraction < highPassThruZone
                ? 0
                : 20 * pow(50, (fraction - highPassThruZone) / (1 - highPassThruZone))
        case .lpf:
            value = fraction >= 1 - lowPassThruZone ? 24_000 : 200 * pow(120, fraction / (1 - lowPassThruZone))
        case .rt:
            value = 0.1 * pow(600, fraction)
        case .preDelay:
            value = fraction * fraction
        case .mix, .width:
            value = fraction * 100
        }
        return parameter.clamped(Float(value))
    }
}

/// The pictures and six faders, one per parameter, MIX last.
struct ReverbEditorView: View {
    @ObservedObject var model: MyFXEditorModel

    /// Fader travel when a drag in a picture began.
    @State private var dragStart = 0.0

    static let height: CGFloat = 609
    static let faderOrder: [ReverbParameter] = [.hpf, .lpf, .rt, .preDelay, .width, .mix]

    var body: some View {
        MyFXEditorView(model: model, title: "MyReverb", minimumHeight: Self.height) {
            MyFXSubtitle("PLATE REVERB")
        } picture: {
            pictures
        } faders: {
            ForEach(Self.faderOrder, id: \.self) { parameter in
                fader(parameter)
            }
        }
    }

    private func value(_ parameter: ReverbParameter) -> Float {
        model.value(parameter.address)
    }

    /// The decay graph; under it the filters and the width.
    private var pictures: some View {
        MyFXStrip {
            VStack(spacing: 3) {
                ReverbDecayGraph(
                    reverbTime: Double(value(.rt)),
                    preDelay: Double(value(.preDelay)),
                    mix: Double(value(.mix)) / 100,
                    edits: edits
                )
                .frame(height: 104)
                .clipShape(RoundedRectangle(cornerRadius: 2))
                .help("The dry sound, the pre-delay and the reverb's fall by 60 dB; drag sideways for PD (left) or RT (right)")
                HStack(spacing: 3) {
                    ReverbFilterGraph(highPass: Double(value(.hpf)), lowPass: Double(value(.lpf)), edits: edits)
                        .clipShape(RoundedRectangle(cornerRadius: 2))
                        .help("What HPF and LPF leave of the reverb; drag sideways for HPF (left) or LPF (right)")
                    ReverbWidthPicture(width: Double(value(.width)) / 100, edits: edits)
                        .frame(width: 110)
                        .clipShape(RoundedRectangle(cornerRadius: 2))
                        .help("How far the reverb spreads between the speakers; drag sideways for WIDTH")
                }
                .frame(height: 66)
            }
            .padding(3)
        }
    }

    private var edits: ReverbPictureEdits {
        ReverbPictureEdits(
            begin: { parameter in
                dragStart = ReverbFaderTaper.fraction(for: parameter, value: value(parameter))
                model.set(parameter.address, value(parameter), event: .touch)
            },
            change: { parameter, travel in
                model.set(parameter.address, ReverbFaderTaper.value(for: parameter, fraction: dragStart + travel))
            },
            end: { parameter in model.set(parameter.address, value(parameter), event: .release) },
            reset: { parameter in model.setOnce(parameter.address, parameter.defaultValue) }
        )
    }

    private func fader(_ parameter: ReverbParameter) -> MyFXFaderColumn {
        MyFXFaderColumn(
            parameter: parameter,
            model: model,
            fraction: { ReverbFaderTaper.fraction(for: parameter, value: $0) },
            value: { ReverbFaderTaper.value(for: parameter, fraction: $0) }
        )
    }
}
