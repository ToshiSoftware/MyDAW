import AudioToolbox
import SwiftUI
#if canImport(MyPlugInCore)
import MyPlugInCore
#endif

// MyDelay's editor, 300 x 540: the shared MyFX frame (meters, MyDAW mixer look)
// with a mode menu in the header, the echo pattern, the SYNC row, and the faders that mode uses
// (with SYNC on, TIME steps through note lengths). Type names start
// with "Delay" because MyDAW compiles this file into its own module.

/// Fader travel (0 = bottom, 1 = top) for each parameter.
enum DelayFaderTaper {
    /// Time: 1 ms to 10 s, logarithmic (four decades, 1 ms at the bottom).
    static func fraction(for parameter: DelayParameter, value: Float) -> Double {
        let value = Double(parameter.clamped(value))
        switch parameter {
        case .time:
            return log10(value / 0.001) / 4
        case .mode, .sync, .syncNote, .syncType:
            return value / Double(parameter.range.upperBound)
        case .feedback, .width, .mix:
            return value / 100
        }
    }

    static func value(for parameter: DelayParameter, fraction: Double) -> Float {
        let fraction = min(max(fraction, 0), 1)
        switch parameter {
        case .time:
            return parameter.clamped(Float(0.001 * pow(10, 4 * fraction)))
        case .mode, .sync, .syncNote, .syncType:
            return parameter.clamped(Float(fraction) * parameter.range.upperBound)
        case .feedback, .width, .mix:
            return parameter.clamped(Float(fraction * 100))
        }
    }

    /// The faders shown in `mode`, left to right.
    static func faders(for mode: DelayMode) -> [DelayParameter] {
        [.time]
            + (mode.usesFeedback ? [.feedback] : [])
            + (mode.usesWidth ? [.width] : [])
            + [.mix]
    }
}

struct DelayEditorView: View {
    @ObservedObject var model: MyFXEditorModel
    let tempo: MyFXTempo

    static let height: CGFloat = 540

    private var mode: DelayMode {
        DelayMode(rawValue: Int(model.value(DelayParameter.mode.address))) ?? .stereo
    }

    var body: some View {
        MyFXEditorView(model: model, title: "MyDelay", minimumHeight: Self.height) {
            MyFXMenuPicker(options: DelayMode.allCases.map(\.displayName), selection: mode.rawValue) { index in
                model.setOnce(DelayParameter.mode.address, Float(index))
            }
        } picture: {
            pattern
        } faders: {
            VStack(spacing: 12) {
                MyFXTempoSyncRow(model: model, tempo: tempo, syncAddress: DelayParameter.sync.address,
                                 lengthAddress: DelayParameter.syncNote.address,
                                 typeAddress: DelayParameter.syncType.address)
                HStack(spacing: 0) {
                    ForEach(DelayFaderTaper.faders(for: mode), id: \.self) { parameter in
                        fader(parameter)
                    }
                }
            }
        }
    }

    private func value(_ parameter: DelayParameter) -> Float {
        model.value(parameter.address)
    }

    private var pattern: some View {
        MyFXStrip {
            Group {
                if value(.sync) >= 0.5 {
                    // The tempo arrives with the audio, so poll it.
                    TimelineView(.periodic(from: .now, by: 0.25)) { _ in graph }
                } else {
                    graph
                }
            }
            .frame(height: 104)
            .clipShape(RoundedRectangle(cornerRadius: 2))
            .padding(3)
            .help("The echoes of a short sound on the left and right outputs; white is the dry sound")
        }
    }

    private var graph: some View {
        DelayPatternGraph(
            mode: mode,
            time: DelayKernel.time(value, tempo: tempo),
            feedback: Double(value(.feedback)) / 100,
            width: Double(value(.width)) / 100,
            mix: Double(value(.mix)) / 100
        )
    }

    private func fader(_ parameter: DelayParameter) -> MyFXFaderColumn {
        if parameter == .time && model.value(DelayParameter.sync.address) >= 0.5 {
            return MyFXFaderColumn(syncedName: parameter.displayName, model: model,
                                   lengthAddress: DelayParameter.syncNote.address,
                                   typeAddress: DelayParameter.syncType.address)
        }
        return MyFXFaderColumn(
            parameter: parameter,
            model: model,
            fraction: { DelayFaderTaper.fraction(for: parameter, value: $0) },
            value: { DelayFaderTaper.value(for: parameter, fraction: $0) }
        )
    }
}
