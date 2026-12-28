import AudioToolbox
import SwiftUI
#if canImport(MyPlugInCore)
import MyPlugInCore
#endif

// MyExpander's editor, 300 x 402: header, channel name, IN/OUT meters, the
// curve with the GR meter and THRESH / RATIO / RANGE, and the times with
// LOOK AHEAD. Type names start with "Expander" because MyDAW compiles this
// file into its own module.

/// Knob travel (0 ... 1): RATIO, ATTACK and RELEASE logarithmic, HOLD
/// square (fine steps for short holds), the rest linear.
enum ExpanderTaper {
    static func fraction(_ parameter: ExpanderParameter, _ value: Float) -> Double {
        let low = Double(parameter.range.lowerBound)
        let high = Double(parameter.range.upperBound)
        let value = Double(parameter.clamped(value))
        switch parameter {
        case .ratio, .attack, .release: return log(value / low) / log(high / low)
        case .hold: return (value / high).squareRoot()
        default: return (value - low) / (high - low)
        }
    }

    static func value(_ parameter: ExpanderParameter, _ fraction: Double) -> Float {
        let low = Double(parameter.range.lowerBound)
        let high = Double(parameter.range.upperBound)
        let fraction = min(max(fraction, 0), 1)
        switch parameter {
        case .ratio, .attack, .release: return parameter.clamped(Float(low * pow(high / low, fraction)))
        case .hold: return parameter.clamped(Float(high * fraction * fraction))
        default: return parameter.clamped(Float(low + fraction * (high - low)))
        }
    }
}

struct ExpanderEditorView: View {
    @ObservedObject var model: MyFXEditorModel
    @ObservedObject var display: ExpanderDisplayModel

    var body: some View {
        VStack(spacing: 4) {
            header
            MyFXChannelLabel(name: model.channelName)
            meters
            curveSection
            timeSection
        }
        .padding(.horizontal, 8)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .frame(minWidth: 300, maxWidth: .infinity, minHeight: 402, maxHeight: .infinity, alignment: .top)
        .background(MyFXPalette.background)
    }

    private func value(_ parameter: ExpanderParameter) -> Float {
        model.value(parameter.address)
    }

    private var header: some View {
        HStack {
            Text("MyExpander")
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(.white.opacity(0.75))
            Spacer()
            MyFXSubtitle("EXPANDER / GATE")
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

    // MARK: Curve

    private var curveSection: some View {
        MyFXStrip {
            HStack(spacing: 6) {
                graph
                    .clipShape(RoundedRectangle(cornerRadius: 2))
                VStack(spacing: 2) {
                    ExpanderReductionMeter(reduction: display.reduction)
                        .frame(width: 8)
                    Text(String(format: "%.0f", display.reduction))
                        .font(.system(size: 8, weight: .semibold, design: .monospaced))
                        .foregroundColor(ExpanderColors.closed)
                    Text("GR")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundColor(MyFXPalette.heading)
                }
                .frame(width: 18)
                VStack(spacing: 6) {
                    knob(.threshold)
                    knob(.ratio)
                    knob(.range)
                }
                .frame(width: 56)
            }
            .padding(5)
        }
        .frame(height: 196)
    }

    private var graph: some View {
        ExpanderGraph(
            curve: ExpanderCurve(threshold: Double(value(.threshold)), ratio: Double(value(.ratio)),
                                 range: Double(value(.range))),
            level: display.level,
            onBegin: { corner in send(parameters(of: corner), .touch) },
            onThreshold: { set(.threshold, $0) },
            onFloor: { ratio, range in
                set(.ratio, ratio)
                set(.range, range)
            },
            onEnd: { corner in send(parameters(of: corner), .release) },
            onReset: { corner in
                for parameter in parameters(of: corner) { model.setOnce(parameter.address, parameter.defaultValue) }
            }
        )
        .help("Drag the upper corner for THRESH, the lower one for RATIO and RANGE; the ring is the level now")
    }

    private func parameters(of corner: ExpanderGraph.Corner) -> [ExpanderParameter] {
        corner == .threshold ? [.threshold] : [.ratio, .range]
    }

    private func set(_ parameter: ExpanderParameter, _ value: Double) {
        model.set(parameter.address, parameter.clamped(Float(value)))
    }

    private func send(_ parameters: [ExpanderParameter], _ event: AUParameterAutomationEventType) {
        for parameter in parameters { model.set(parameter.address, value(parameter), event: event) }
    }

    // MARK: Times

    private var timeSection: some View {
        MyFXStrip {
            HStack(spacing: 0) {
                knob(.attack)
                knob(.hold)
                knob(.release)
                let parameter = ExpanderParameter.lookAhead
                MyFXToggleButton(parameter.displayName, isOn: value(parameter) >= 0.5, width: 72,
                                 help: "Opens just before a note arrives, so its start is not cut") {
                    model.setOnce(parameter.address, value(parameter) >= 0.5 ? 0 : 1)
                }
                .padding(.horizontal, 4)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 8)
        }
    }

    private func knob(_ parameter: ExpanderParameter) -> some View {
        MyFXKnob(parameter, model: model, tint: ExpanderColors.curve, diameter: 32,
                 fraction: { ExpanderTaper.fraction(parameter, $0) },
                 value: { ExpanderTaper.value(parameter, $0) })
    }
}
