import SwiftUI
import AppKit

/// The piano roll in the bottom panel (switched with the mixer): an
/// inspector, a toolbar and the canvas with keyboard, ruler, notes and
/// velocity lane.
struct PianoRollView: View {
    @ObservedObject var projectState: ProjectState
    @ObservedObject var controller: PianoRollController

    init(projectState: ProjectState) {
        self.projectState = projectState
        self.controller = projectState.pianoRoll
    }

    var body: some View {
        content
            .sheet(isPresented: $controller.isShowingLaneSetup) {
                LaneSetupView(controller: controller)
            }
    }

    @ViewBuilder private var content: some View {
        if let track = controller.track, let clip = controller.clip {
            HStack(spacing: 0) {
                PianoRollInspector(controller: controller, track: track)
                    .frame(width: 170)
                Rectangle().fill(Color.white.opacity(0.12)).frame(width: 1)
                VStack(spacing: 0) {
                    PianoRollToolbar(controller: controller, projectState: projectState)
                    if controller.showsChordLane, let chordTrack = projectState.chordTrack {
                        PianoRollChordLane(chordTrack: chordTrack, controller: controller, track: track,
                                           projectState: projectState, tempoMap: projectState.tempoMap)
                            .padding(.trailing, PanelScrollBar.height)
                            .background(Color(red: 0.12, green: 0.13, blue: 0.15))
                    }
                    HStack(spacing: 0) {
                        PianoRollCanvasHost(controller: controller, projectState: projectState, track: track, clip: clip)
                        // Beside the rows only: the ruler and the lane below do not scroll with them.
                        GeometryReader { geometry in
                            PanelVerticalScrollBar(
                                position: controller.verticalScrollPosition,
                                top: PianoRollCanvas.rulerHeight,
                                bottom: PianoRollCanvas.laneTabHeight
                                    + PianoRollCanvas.shownLaneHeight(controller.laneHeight, viewHeight: geometry.size.height)
                            )
                        }
                        .frame(width: PanelScrollBar.height)
                    }
                    // Starts at the grid, as the arranger's starts at the tracks.
                    PianoRollScrollBar(controller: controller, track: track)
                        .padding(.trailing, PanelScrollBar.height)
                        .background(Color(red: 0.12, green: 0.13, blue: 0.15))
                }
            }
        } else {
            Text("Double-click a MIDI clip to edit it here.")
                .font(.system(size: 12))
                .foregroundColor(.white.opacity(0.5))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// The dialog of the three-line tab: which controls have a tab over the
/// lower lane, the shown ones left and the others right. Changes apply at
/// once. The velocity always has its tab and is not listed.
struct LaneSetupView: View {
    typealias Lane = PianoRollController.Lane
    @ObservedObject var controller: PianoRollController
    @State private var shownSelection: Set<Lane> = []
    @State private var hiddenSelection: Set<Lane> = []
    @State private var searchText = ""

    private var shownLanes: [Lane] { Lane.all.filter { $0 != .velocity && controller.shownLanes.contains($0) } }

    /// The lanes to add that match the search, by name or number.
    private var hiddenLanes: [Lane] {
        let search = searchText.trimmingCharacters(in: .whitespaces)
        return Lane.all.filter { lane in
            guard !controller.shownLanes.contains(lane) else { return false }
            return search.isEmpty || lane.title.localizedCaseInsensitiveContains(search)
                || (lane.controlNumberText?.localizedCaseInsensitiveContains(search) ?? false)
        }
    }

    var body: some View {
        let used = controller.usedLanes
        // A search may have hidden selected rows; only those in view move.
        let toAdd = hiddenSelection.intersection(hiddenLanes)
        VStack(alignment: .leading, spacing: 12) {
            Text("Controls Under the Piano Roll")
                .font(.headline)
            HStack(alignment: .top, spacing: 10) {
                list(title: Text("Always Shown"), lanes: shownLanes, used: used, selection: $shownSelection, move: hide)
                VStack(spacing: 10) {
                    Button { show(toAdd) } label: { Text("<< Add").frame(width: 76) }
                        .disabled(toAdd.isEmpty)
                    Button { hide(shownSelection) } label: { Text("Remove >>").frame(width: 76) }
                        .disabled(shownSelection.isEmpty)
                }
                .padding(.top, 48)
                VStack(spacing: 8) {
                    searchField
                    list(title: Text("Can Be Added"), lanes: hiddenLanes, used: used, selection: $hiddenSelection, move: show)
                }
            }
            Text("Double-click a control to move it. Removing a control does not delete its data. ＊ This track has data for it, so its tab is shown even when not chosen.")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Restore Defaults") {
                    controller.setShownLanes(Lane.defaults)
                    clearSelections()
                }
                Spacer()
                Button("Close") { controller.isShowingLaneSetup = false }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 760, height: 540)
        .onExitCommand { controller.isShowingLaneSetup = false }
    }

    private var searchField: some View {
        HStack(spacing: 4) {
            TextField("Search", text: $searchText)
                .textFieldStyle(.roundedBorder)
            Button { searchText = "" } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain)
                .foregroundColor(.secondary)
                .disabled(searchText.isEmpty)
        }
    }

    private func list(title: Text, lanes: [Lane], used: Set<Lane>, selection: Binding<Set<Lane>>,
                      move: @escaping (Set<Lane>) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            title.font(.system(size: 12, weight: .semibold))
            List(lanes, selection: selection) { lane in
                HStack(spacing: 8) {
                    Text(verbatim: lane.controlNumberText ?? "")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundColor(.secondary)
                        .frame(width: 46, alignment: .leading)
                    Text(verbatim: (used.contains(lane) ? "＊" : "") + lane.title).lineLimit(1)
                    Spacer(minLength: 0)
                }
                .font(.system(size: 12))
                .tag(lane)
            }
            .contextMenu(forSelectionType: Lane.self, menu: { _ in }, primaryAction: move)
            .border(Color.secondary.opacity(0.3))
        }
    }

    private func show(_ lanes: Set<Lane>) {
        controller.setShownLanes(controller.shownLanes.union(lanes))
        clearSelections()
    }

    private func hide(_ lanes: Set<Lane>) {
        controller.setShownLanes(controller.shownLanes.subtracting(lanes))
        clearSelections()
    }

    private func clearSelections() {
        shownSelection = []
        hiddenSelection = []
    }
}

/// The key column's width depends on the track's instrument.
private struct PianoRollScrollBar: View {
    @ObservedObject var controller: PianoRollController
    @ObservedObject var track: AudioTrack

    var body: some View {
        PanelScrollBar(position: controller.scrollPosition,
                       leading: controller.drumKit == nil ? PianoRollCanvas.keyboardWidth : PianoRollCanvas.drumKeyWidth)
    }
}

private struct PianoRollInspector: View {
    @ObservedObject var controller: PianoRollController
    @ObservedObject var track: AudioTrack

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            content
        }
        .background(Color(red: 0.13, green: 0.14, blue: 0.16))
    }

    private var content: some View {
        // Everything below the default velocity changes the selected notes
        // (nothing without a selection).
        let enabled = controller.hasSelection
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Rectangle().fill(track.color).frame(width: 4, height: 16)
                Text(track.name)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.white.opacity(0.9))
                    .lineLimit(1)
            }

            section("Default Values")
            caption("Velocity")
            sliderRow(value: $controller.defaultVelocity, range: 1...127)
            // Also the grid for quantize, the pencil and snapping.
            caption("Note Length / Quantize")
            HStack(spacing: 4) {
                Picker("", selection: $controller.gridDivision) {
                    ForEach(PianoRollController.divisions, id: \.self) { division in
                        Text(verbatim: "1/\(division)").tag(division)
                    }
                }
                .labelsHidden()
                .frame(width: 60)
                Picker("", selection: $controller.isTripletGrid) {
                    Text("Straight").tag(false)
                    Text("Triplet").tag(true)
                }
                .labelsHidden()
                .frame(width: 84)
            }
            caption("Quantize Strength")
            sliderRow(value: $controller.quantizeStrength, range: 1...100, suffix: "%")
            if !controller.isTripletGrid {
                caption("Quantize Swing")
                sliderRow(value: $controller.quantizeSwing, range: PianoRollController.quantizeSwingRange, suffix: "%")
                    .help("Delays every second grid line (0: straight, 33: triplet feel, 50: dotted)")
            }

            Divider()
            section("Note Length Adjustment")
            HStack(spacing: 4) {
                Picker("", selection: $controller.fixedLengthDivision) {
                    ForEach(PianoRollController.divisions, id: \.self) { division in
                        Text(verbatim: "1/\(division)").tag(division)
                    }
                }
                .labelsHidden()
                .frame(width: 60)
                Picker("", selection: $controller.fixedLengthIsTriplet) {
                    Text("Straight").tag(false)
                    Text("Triplet").tag(true)
                }
                .labelsHidden()
                .frame(width: 84)
            }
            HStack(spacing: 4) {
                applyButton("Fixed Length", enabled: enabled) { controller.applyFixedLength() }
                applyButton("Remove Overlaps", enabled: enabled) { controller.removeOverlaps() }
            }
            applyButton("Legato", enabled: enabled) { controller.applyLegato() }
                .help("Ends each selected note where the next one starts")

            Divider()
            section("Velocity Adjustment")
            valueRow(value: $controller.fixedVelocity, range: 1...127, suffix: "",
                     button: "Fixed", enabled: enabled) { controller.applyFixedVelocity() }
            valueRow(value: $controller.velocityScalePercent, range: 1...400, suffix: "%",
                     button: "Scale", enabled: enabled) { controller.applyVelocityScale() }
            valueRow(value: $controller.velocityOffset, range: -127...127, suffix: "", signed: true,
                     button: "Offset", enabled: enabled) { controller.applyVelocityOffset() }

            // On a drum kit a pitch is a kind of hit, so there is nothing to transpose.
            if controller.drumKit == nil {
                Divider()
                section("Transpose")
                valueRow(value: $controller.transposeSemitones, range: -48...48, suffix: "", signed: true,
                         button: "Apply Transpose", enabled: enabled) {
                    controller.transposeSelection(by: controller.transposeSemitones)
                }

                Divider()
                section("Octave Shift")
                HStack(spacing: 4) {
                    applyButton("-12", enabled: enabled) { controller.transposeSelection(by: -12) }
                    applyButton("+12", enabled: enabled) { controller.transposeSelection(by: 12) }
                }
            }

            Divider()
            section("Swing Adjustment")
            rangeRow("Velocity", down: $controller.swingVelocityDown, up: $controller.swingVelocityUp, limit: 127)
            rangeRow("Start", down: $controller.swingStartEarlier, up: $controller.swingStartLater, limit: 128)
                .help("In 1/128 of a bar")
            applyButton("Apply Swing", enabled: enabled) { controller.applySwing() }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func caption(_ key: LocalizedStringKey) -> some View {
        Text(key).font(.system(size: 10)).foregroundColor(.white.opacity(0.7)).lineLimit(1).minimumScaleFactor(0.85)
    }

    /// A slider with its number beside it, to drag or to type.
    private func sliderRow(value: Binding<Int>, range: ClosedRange<Int>, suffix: String = "") -> some View {
        HStack(spacing: 6) {
            Slider(value: Binding(get: { Double(value.wrappedValue) },
                                  set: { number in
                                      let whole = Int(number.rounded())
                                      if whole != value.wrappedValue { value.wrappedValue = whole }
                                  }),
                   in: Double(range.lowerBound)...Double(range.upperBound))
                .controlSize(.mini)
            NumberField(value: value, range: range, suffix: suffix)
        }
    }

    private func section(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .font(.system(size: 11, weight: .bold))
            .foregroundColor(.white.opacity(0.85))
    }

    /// A label and "−[10] 〜 +[10]" below it.
    private func rangeRow(_ label: LocalizedStringKey, down: Binding<Int>, up: Binding<Int>, limit: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            caption(label)
            HStack(spacing: 2) {
                Text(verbatim: "−").font(.system(size: 11, weight: .semibold))
                NumberField(value: down, range: 0...limit)
                Text(verbatim: "〜").font(.system(size: 10)).foregroundColor(.white.opacity(0.6))
                Text(verbatim: "+").font(.system(size: 11, weight: .semibold))
                NumberField(value: up, range: 0...limit)
            }
        }
    }

    /// Buttons as large as the pull-downs.
    private func applyButton(_ key: LocalizedStringKey, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(key).font(.system(size: 12))
        }
        .controlSize(.regular)
        .disabled(!enabled)
    }

    private func valueRow(
        value: Binding<Int>,
        range: ClosedRange<Int>,
        suffix: String,
        signed: Bool = false,
        button: LocalizedStringKey,
        enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 4) {
            NumberField(value: value, range: range, signed: signed, suffix: suffix)
            applyButton(button, enabled: enabled, action: action)
        }
    }
}

/// A number typed in and confirmed with Return (or by leaving the field).
/// Values outside `range` go to its nearest end; text that is no number
/// goes back to the value.
private struct NumberField: View {
    @Binding var value: Int
    let range: ClosedRange<Int>
    var signed = false
    var suffix = ""
    @State private var text = ""
    @FocusState private var isFocused: Bool

    static let width: CGFloat = 58

    var body: some View {
        HStack(spacing: 2) {
            TextField("", text: $text)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .multilineTextAlignment(.trailing)
                .focused($isFocused)
                .onSubmit(commit)
                .onChange(of: isFocused) { focused in
                    if !focused { commit() }
                }
            Text(verbatim: suffix)
                .font(.system(size: 10))
                .foregroundColor(.white.opacity(0.7))
                .frame(width: 10, alignment: .leading)
        }
        .frame(width: Self.width)
        .onAppear { text = formatted(value) }
        .onChange(of: value) { text = formatted($0) }
    }

    private func formatted(_ number: Int) -> String {
        (signed && number > 0 ? "+" : "") + "\(number)"
    }

    private func commit() {
        let digits = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "+", with: "")
        if let number = Int(digits) {
            value = min(range.upperBound, max(range.lowerBound, number))
        }
        text = formatted(value)
    }
}

private struct PianoRollToolbar: View {
    @ObservedObject var controller: PianoRollController
    @ObservedObject var projectState: ProjectState

    private static let tools: [(PianoRollController.Tool, String, LocalizedStringKey)] = [
        (.arrow, "cursorarrow", "Arrow Tool"),
        (.pencil, "pencil", "Pencil Tool"),
        (.eraser, "eraser", "Eraser Tool"),
    ]

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Self.tools, id: \.0) { tool, symbol, help in
                Button {
                    controller.tool = tool
                } label: {
                    Image(systemName: symbol)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(controller.tool == tool ? .white : .white.opacity(0.6))
                        .frame(width: 26, height: 20)
                        .background(controller.tool == tool ? Color.accentColor : Color.white.opacity(0.08))
                        .cornerRadius(3)
                }
                .buttonStyle(PlainButtonStyle())
                .help(help)
            }
            Divider().frame(height: 16).padding(.horizontal, 4)
            // Quantize: [Q] runs it; the three modes beside it say what moves.
            Button {
                controller.quantize()
            } label: {
                Text(verbatim: "Qtz")
                    .font(.system(size: 11, weight: .black))
                    .foregroundColor(controller.canQuantize ? .black : .white.opacity(0.35))
                    .frame(width: 52, height: 20)
                    .background(controller.canQuantize ? Color.orange : Color.white.opacity(0.12))
                    .cornerRadius(3)
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(!controller.canQuantize)
            .help("Quantize the selected notes (Q)")
            QuantizeModeButton(label: "|←", isOn: controller.quantizesStart,
                               help: "Quantize Note Starts") { controller.toggleQuantizeStart() }
            QuantizeModeButton(label: "→|", isOn: controller.quantizesEnd,
                               help: "Quantize Note Ends") { controller.toggleQuantizeEnd() }
            QuantizeModeButton(label: "|←|", isOn: controller.quantizeKeepsLength,
                               help: "Quantize Note Starts, Keeping Their Length") { controller.toggleQuantizeKeepsLength() }
            Divider().frame(height: 16).padding(.horizontal, 4)
            // Audition on or off (not a tool): notes sound as they are
            // picked or moved.
            Button {
                controller.auditionsNotes.toggle()
            } label: {
                Image(systemName: controller.auditionsNotes ? "speaker.wave.2.fill" : "speaker.wave.2")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(controller.auditionsNotes ? .black : .white.opacity(0.6))
                    .frame(width: 26, height: 20)
                    .background(controller.auditionsNotes ? Color.orange : Color.white.opacity(0.08))
                    .cornerRadius(3)
            }
            .buttonStyle(PlainButtonStyle())
            .help(controller.auditionsNotes ? "Audition Notes: On" : "Audition Notes: Off")
            Divider().frame(height: 16).padding(.horizontal, 4)
            // Orange while on, as the transport bar's snap button.
            Button {
                projectState.snapToGrid.toggle()
            } label: {
                Image(systemName: "squareshape.split.3x3")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(projectState.snapToGrid ? .black : .white.opacity(0.6))
                    .frame(width: 26, height: 20)
                    .background(projectState.snapToGrid ? Color.orange : Color.white.opacity(0.08))
                    .cornerRadius(3)
            }
            .buttonStyle(PlainButtonStyle())
            .modifier(SnapBlink(isSnapping: projectState.snapToGrid))
            .help("Snap to Grid")
            Toggle(isOn: $controller.followsArranger) {
                Image(systemName: "arrow.left.and.right.square")
                    .font(.system(size: 11))
            }
            .toggleStyle(.button)
            .help("Follow the Track View (scrolls with the playhead)")
            Divider().frame(height: 16).padding(.horizontal, 4)
            // A project without a chord track gets one, in the track view too.
            let showsChords = controller.showsChordLane && projectState.chordTrack != nil
            markButton("music.quarternote.3", isOn: showsChords, color: ChordLaneCanvas.boxColor) {
                controller.showsChordLane = !showsChords
                if !showsChords, projectState.chordTrack == nil { projectState.showChordTrack() }
            }
            .help("Chord Track over the Piano Roll")
            markButton("music.note", isOn: controller.coloursByChord, color: .systemRed) {
                controller.marksNotesOutsideChords.toggle()
            }
            .disabled(projectState.chordTrack == nil || controller.drumKit != nil)
            .opacity(projectState.chordTrack == nil || controller.drumKit != nil ? 0.4 : 1)
            .help("Show Notes Outside the Chord in Red")
            Spacer()
            Button { controller.zoom(by: 1 / 1.5) } label: { Image(systemName: "minus.magnifyingglass") }
                .buttonStyle(PlainButtonStyle())
                .help("Zoom Out")
            Button { controller.zoom(by: 1.5) } label: { Image(systemName: "plus.magnifyingglass") }
                .buttonStyle(PlainButtonStyle())
                .help("Zoom In")
        }
        .foregroundColor(.white.opacity(0.75))
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(Color(red: 0.15, green: 0.16, blue: 0.18))
    }

    private func markButton(_ symbol: String, isOn: Bool, color: NSColor, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(isOn ? .white : .white.opacity(0.6))
                .frame(width: 26, height: 20)
                .background(isOn ? Color(nsColor: color).opacity(0.85) : Color.white.opacity(0.08))
                .cornerRadius(3)
        }
        .buttonStyle(PlainButtonStyle())
    }
}

/// One of the quantize mode switches.
private struct QuantizeModeButton: View {
    let label: String
    let isOn: Bool
    let help: LocalizedStringKey
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(verbatim: label)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundColor(isOn ? .black : .white.opacity(0.6))
                .frame(width: 30, height: 20)
                .background(isOn ? Color.cyan.opacity(0.85) : Color.white.opacity(0.08))
                .cornerRadius(3)
        }
        .buttonStyle(PlainButtonStyle())
        .help(help)
    }
}

/// Hosts the AppKit canvas; redrawn whenever the clip, the track or the
/// editor's settings change.
private struct PianoRollCanvasHost: NSViewRepresentable {
    @ObservedObject var controller: PianoRollController
    @ObservedObject var projectState: ProjectState
    @ObservedObject var track: AudioTrack
    @ObservedObject var clip: MIDIClip

    func makeNSView(context: Context) -> PianoRollCanvas {
        PianoRollCanvas(controller: controller, projectState: projectState)
    }

    func updateNSView(_ canvas: PianoRollCanvas, context: Context) {
        canvas.contentDidChange()
    }

    static func dismantleNSView(_ canvas: PianoRollCanvas, coordinator: ()) {
        canvas.stopPlayheadTimer()
    }
}

// MARK: - Canvas

/// Keyboard (left), ruler (top), note grid and velocity lane (bottom) in
/// one view that scrolls itself: the wheel scrolls, Cmd-wheel zooms in
/// time and Option-wheel zooms the rows; the scroll bar under it
/// (`PianoRollController.scrollPosition`) scrolls in time, the one at its
/// right edge (`verticalScrollPosition`) scrolls the rows. C3 is MIDI note 60.
final class PianoRollCanvas: NSView {
    private let controller: PianoRollController
    private weak var projectState: ProjectState?

    static let keyboardWidth: CGFloat = 52
    /// A drum instrument's column: the drum's name, then its hits.
    static let drumKeyWidth: CGFloat = 164
    private static let drumNameWidth: CGFloat = 66
    static let rulerHeight: CGFloat = 22
    /// The row of lane tabs (Velocity, Pitch Bend, ...) above the lane.
    static let laneTabHeight: CGFloat = 18

    /// The lane's height in a view this tall: a lane made higher than normal
    /// gives way in a low panel, so some rows stay in view.
    static func shownLaneHeight(_ height: Double, viewHeight: CGFloat) -> CGFloat {
        let room = viewHeight - rulerHeight - laneTabHeight - 60
        return min(CGFloat(height), max(CGFloat(PianoRollController.defaultLaneHeight), room))
    }
    private static let laneTabFont = NSFont.systemFont(ofSize: 10, weight: .bold)
    private static let edgeZone: CGFloat = 5

    /// Left edge of the grid in timeline ticks, and the grid's vertical
    /// scroll in points (0: pitch 127 at the top).
    private var scrollTick: Double = 0
    private var scrollY: CGFloat = 0
    private var handledScrollRequest = -1
    private var playheadTimer: Timer?
    private var lastPlayheadX: CGFloat = -1
    private var outsideClickMonitor: Any?
    private var needsFit = false
    /// How far the lane tabs are scrolled, when they do not all fit.
    private var laneTabScroll: CGFloat = 0
    private var laneTabWidths: [String: CGFloat] = [:]
    /// The note under the pointer and where the pointer is, for the
    /// key / velocity tip drawn beside it.
    private var hoveredNote: Int?
    private var hoverPoint: NSPoint = .zero

    /// The rows when the track's instrument is a drum instrument; nil for
    /// the keyboard (one row per pitch).
    private var drumLayout: DrumRollLayout?

    private enum Drag {
        case none
        /// `lastPitchDelta`: in rows on a drum instrument.
        case move(anchor: Int, originals: [Int: MIDINote], startTick: Int, startPitch: Int, startRow: Int, lastPitchDelta: Int)
        case resizeEnd(anchor: Int, originals: [Int: MIDINote], startTick: Int)
        case resizeStart(anchor: Int, originals: [Int: MIDINote], startTick: Int)
        case rubberBand(start: NSPoint, current: NSPoint, base: Set<Int>)
        case erase
        case keyboard(pitch: Int)
        case velocity(lastX: CGFloat, lastValue: Int)
        /// A velocity dot dragged up or down (relative to the press), sounding
        /// its note every half second at the velocity reached. `originals`
        /// holds the velocities at the press of every note that changes: the
        /// selected ones in proportion when the note is one of them.
        case velocityNote(index: Int, startY: CGFloat, originals: [Int: UInt8])
        /// A frame drawn in the velocity lane, selecting the notes whose dot
        /// is inside.
        case velocityBand(start: NSPoint, current: NSPoint, base: Set<Int>)
        /// Option-drag in the velocity lane: a straight line from the press.
        case velocityLine(startX: CGFloat, startValue: Int, current: NSPoint, originals: [Int: UInt8])
        case ruler
        /// The lane made higher or lower by the empty part of its tab row.
        case laneHeight(startY: CGFloat, startHeight: CGFloat)
        /// Controller lanes (all but the velocity), in content
        /// ticks: pencil freehand, Option-pencil straight line (over the
        /// events at the press), eraser, and the arrow dragging the selected
        /// points or drawing a frame that selects them.
        case laneDraw(last: (tick: Int, value: Int))
        case laneLine(start: (tick: Int, value: Int), originals: [MIDIChannelEvent])
        case laneErase(lastX: CGFloat)
        /// `events`, `targets`: at the press. The first 3 points of movement
        /// decide between time and value, so one does not disturb the other.
        case lanePoints(anchor: Int, targets: Set<Int>, events: [MIDIChannelEvent], start: NSPoint, movesTime: Bool?)
        case laneBand(start: NSPoint, current: NSPoint, base: Set<Int>)
    }
    private var drag: Drag = .none
    /// Repeats the dragged velocity dot's note (one at a time).
    private var velocityAuditionTimer: Timer?
    private var velocityAuditionPitch: Int?
    private static let velocityAuditionInterval: TimeInterval = 0.5
    /// How near the pointer must be to a velocity dot to grab it.
    private static let velocityDotGrabRadius: CGFloat = 5

    init(controller: PianoRollController, projectState: ProjectState) {
        self.controller = controller
        self.projectState = projectState
        super.init(frame: .zero)
        wantsLayer = true
        controller.scrollPosition.scroll = { [weak self] tick in self?.scrollFromBar(to: tick) }
        controller.verticalScrollPosition.scroll = { [weak self] y in self?.scrollRowsFromBar(to: y) }
        startPlayheadTimer()
        // A click elsewhere in the window (the arranger's SwiftUI views take
        // no keyboard focus) gives the edit keys back to the arranger.
        outsideClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            onMainThread {
                guard let self, let window = self.window, event.window === window,
                      window.firstResponder === self,
                      !self.bounds.contains(self.convert(event.locationInWindow, from: nil)) else { return }
                window.makeFirstResponder(nil)
            }
            return event
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func becomeFirstResponder() -> Bool {
        controller.hasKeyFocus = true
        return true
    }

    override func resignFirstResponder() -> Bool {
        controller.hasKeyFocus = false
        return true
    }

    func contentDidChange() {
        if handledScrollRequest != controller.scrollRequest {
            handledScrollRequest = controller.scrollRequest
            // After this SwiftUI update (the fit changes the zoom it shows),
            // and once the view has its size.
            needsFit = true
            DispatchQueue.main.async { [weak self] in self?.fitIfNeeded() }
        }
        refreshDrumLayout()
        controller.refreshUsedLanes()
        clampScroll()
        needsDisplay = true
    }

    /// Remakes the drum rows when they changed. Not during a move: the rows
    /// must stay as they were at the press, even if the last note of an
    /// "Other" row leaves it.
    private func refreshDrumLayout() {
        if case .move = drag { return }
        guard let kit = controller.drumKit else {
            drumLayout = nil
            return
        }
        let pitches = controller.shownPitches
        if let drumLayout, drumLayout.folded == controller.foldedDrums,
           drumLayout.otherPitches == DrumRollLayout.otherPitches(of: pitches, drums: kit) {
            return
        }
        drumLayout = controller.makeDrumLayout()
    }

    // MARK: Geometry

    private var keyWidth: CGFloat { drumLayout == nil ? Self.keyboardWidth : Self.drumKeyWidth }
    private var rowCount: Int { drumLayout?.rows.count ?? 128 }
    private var clip: MIDIClip? { controller.clip }
    private var ppt: CGFloat { CGFloat(controller.pixelsPerTick) }
    private var rowHeight: CGFloat { CGFloat(controller.rowHeight) }

    private var gridRect: NSRect {
        NSRect(
            x: keyWidth,
            y: Self.rulerHeight,
            width: max(0, bounds.width - keyWidth),
            height: max(0, bounds.height - Self.rulerHeight - velocityHeight - Self.laneTabHeight)
        )
    }

    /// Height of the lane under the notes (velocity, pitch bend, ...).
    private var velocityHeight: CGFloat {
        Self.shownLaneHeight(controller.laneHeight, viewHeight: bounds.height)
    }

    private var velocityRect: NSRect {
        NSRect(x: keyWidth, y: bounds.height - velocityHeight,
               width: max(0, bounds.width - keyWidth), height: velocityHeight)
    }

    private func x(ofTick tick: Int) -> CGFloat {
        keyWidth + CGFloat(Double(tick) - scrollTick) * ppt
    }

    private func tick(atX x: CGFloat) -> Int {
        Int((scrollTick + Double((x - keyWidth) / ppt)).rounded(.down))
    }

    private func row(ofPitch pitch: Int) -> Int {
        drumLayout?.row(ofPitch: pitch) ?? 127 - pitch
    }

    private func y(ofPitch pitch: Int) -> CGFloat {
        y(ofRow: row(ofPitch: pitch))
    }

    private func y(ofRow row: Int) -> CGFloat {
        Self.rulerHeight + CGFloat(row) * rowHeight - scrollY
    }

    private func row(atY y: CGFloat) -> Int {
        max(0, min(rowCount - 1, Int(floor((y - Self.rulerHeight + scrollY) / rowHeight))))
    }

    private func pitch(atY y: CGFloat) -> Int {
        let row = row(atY: y)
        guard let drumLayout else { return 127 - row }
        return drumLayout.rows.indices.contains(row) ? drumLayout.rows[row].pitch : 0
    }

    /// Whether `y` is on a row: the drum rows can end above the grid's bottom.
    private func isOnRow(y: CGFloat) -> Bool {
        y - Self.rulerHeight + scrollY < CGFloat(rowCount) * rowHeight
    }

    private func rect(ofNote index: Int, in clip: MIDIClip) -> NSRect {
        let note = clip.notes[index]
        return rect(of: note, startTick: clip.timelineTick(ofContentTick: note.startTick), lengthTicks: note.lengthTicks)
    }

    private func rect(of note: MIDINote, startTick: Int, lengthTicks: Int) -> NSRect {
        NSRect(x: x(ofTick: startTick), y: y(ofPitch: Int(note.pitch)) + 1,
               width: max(3, CGFloat(lengthTicks) * ppt), height: max(2, rowHeight - 1))
    }

    /// The notes on view: those inside the clip, and the ones being dragged
    /// (the clip grows to hold them at the end). Notes a trim or a split
    /// hides stay out: they moved with the clip, and looked like the notes of
    /// the clip beside it, out of place.
    private func shownNotes(in clip: MIDIClip) -> [Int] {
        let visible = clip.contentOffsetTicks..<(clip.contentOffsetTicks + clip.lengthTicks)
        var dragged: Set<Int> = []
        switch drag {
        case .move, .resizeStart, .resizeEnd: dragged = controller.selection
        default: break
        }
        return clip.notes.indices.filter { visible.contains(clip.notes[$0].startTick) || dragged.contains($0) }
    }

    private func clampScroll() {
        let contentHeight = CGFloat(rowCount) * rowHeight
        scrollY = max(0, min(max(0, contentHeight - gridRect.height), scrollY))
        scrollTick = max(0, scrollTick)
        updateScroller()
    }

    // MARK: Scroll bar

    /// Ticks the grid shows across its width.
    private var visibleTicks: Double { Double(gridRect.width / max(ppt, 1e-9)) }

    /// Ticks the scroll bar spans: from the start to past the clip's end
    /// (half a view more), or to the view's right edge when scrolled further.
    private var scrollableTicks: Double {
        let clipEnd = Double(clip?.endTick ?? 0)
        return max(clipEnd + visibleTicks / 2, scrollTick + visibleTicks)
    }

    private func updateScroller() {
        controller.scrollTick = scrollTick
        if let lane = controller.chordLane {
            lane.wheelTarget = self
            lane.show(scrollTick: scrollTick, pixelsPerTick: controller.pixelsPerTick)
        }
        controller.scrollPosition.report(offset: scrollTick, maximum: scrollableTicks - visibleTicks, page: visibleTicks)
        let height = Double(gridRect.height)
        controller.verticalScrollPosition.report(offset: Double(scrollY),
                                                 maximum: Double(rowCount) * Double(rowHeight) - height, page: height)
    }

    private func scrollRowsFromBar(to y: Double) {
        guard abs(CGFloat(y) - scrollY) >= 0.1 else { return }
        scrollY = CGFloat(y)
        clampScroll()
        needsDisplay = true
    }

    private func scrollFromBar(to tick: Double) {
        guard abs(tick - scrollTick) >= 0.5 else { return }
        controller.followsArranger = false
        scrollTick = tick
        clampScroll()
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        // A taller view can reach past the last row.
        clampScroll()
        fitIfNeeded()
    }

    private func fitIfNeeded() {
        guard needsFit, gridRect.width > 40, gridRect.height > 20 else { return }
        needsFit = false
        scrollToClip()
        needsDisplay = true
    }

    /// Fits the whole clip in the width (a small margin either side), its
    /// notes centred in height. While following the arranger, its time span
    /// stays and only the height is set.
    private func scrollToClip() {
        guard let clip else { return }
        if controller.followsArranger {
            _ = followArranger()
        } else {
            let margin: CGFloat = 24
            let fitted = Double(max(40, gridRect.width - 2 * margin)) / Double(max(1, clip.lengthTicks))
            controller.pixelsPerTick = min(PianoRollController.zoomRange.upperBound,
                                           max(PianoRollController.zoomRange.lowerBound, fitted))
            scrollTick = max(0, Double(clip.startTick) - Double(margin / ppt))
        }
        let rows = clip.audibleNotes.map { row(ofPitch: Int($0.pitch)) }
        let emptyMiddle = drumLayout == nil ? row(ofPitch: 60) : 0
        let middle = rows.isEmpty ? emptyMiddle : (rows.min()! + rows.max()!) / 2
        scrollY = CGFloat(middle) * rowHeight - gridRect.height / 2
        clampScroll()
    }

    /// The topmost note under `point` and whether the point is on its left
    /// or right edge.
    private func note(at point: NSPoint) -> (index: Int, edge: Int)? {
        guard let clip, gridRect.contains(point) else { return nil }
        for index in shownNotes(in: clip).reversed() {
            let noteRect = rect(ofNote: index, in: clip)
            guard noteRect.contains(point) else { continue }
            let zone = min(Self.edgeZone, noteRect.width / 3)
            if point.x >= noteRect.maxX - zone { return (index, 1) }
            if point.x <= noteRect.minX + zone { return (index, -1) }
            return (index, 0)
        }
        return nil
    }

    // MARK: Drawing

    private static func velocityColor(_ velocity: UInt8, muted: Bool) -> NSColor {
        if muted { return NSColor(white: 0.45, alpha: 1) }
        let amount = CGFloat(velocity) / 127
        return NSColor(hue: 0.33 * (1 - amount), saturation: 0.7, brightness: 0.85, alpha: 1)
    }

    /// The chord track's notes, while the notes are coloured by them.
    private var chordTones: ChordTones?

    private func refreshChordTones() {
        guard controller.coloursByChord, let chords = projectState?.chordTrack?.chords else {
            chordTones = nil
            return
        }
        if chordTones?.chords != chords { chordTones = ChordTones(chords: chords) }
    }

    /// By velocity; while the chords decide the colour: red outside the
    /// chord, green in it, blue without a chord, darker when soft.
    private func color(of note: MIDINote, in clip: MIDIClip) -> NSColor {
        guard let chordTones, !note.isMuted else { return Self.velocityColor(note.velocity, muted: note.isMuted) }
        let brightness = 0.6 + 0.35 * CGFloat(note.velocity) / 127
        switch chordTones.holds(pitch: Int(note.pitch), startTick: clip.timelineTick(ofContentTick: note.startTick),
                                lengthTicks: note.lengthTicks) {
        case true?: return NSColor(hue: 0.37, saturation: 0.6, brightness: brightness, alpha: 1)
        case false?: return NSColor(hue: 0, saturation: 0.8, brightness: brightness, alpha: 1)
        case nil: return NSColor(hue: 0.58, saturation: 0.35, brightness: brightness, alpha: 1)
        }
    }

    private static func isBlackKey(_ pitch: Int) -> Bool {
        [1, 3, 6, 8, 10].contains(pitch % 12)
    }

    static func noteName(_ pitch: Int) -> String {
        let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
        return "\(names[pitch % 12])\(pitch / 12 - 2)"
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(calibratedRed: 0.09, green: 0.10, blue: 0.11, alpha: 1).setFill()
        bounds.fill()
        refreshDrumLayout()
        refreshChordTones()
        guard let clip, let projectState else { return }
        let grid = gridRect
        let map = projectState.tempoMap
        drawnTempoMap = map

        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: grid).addClip()
        if let drumLayout {
            drawDrumRows(drumLayout, in: grid)
        } else {
            // Rows: black keys darker, a line under each C.
            let firstPitch = pitch(atY: grid.maxY)
            let lastPitch = pitch(atY: grid.minY)
            for pitch in firstPitch...lastPitch {
                let rowY = y(ofPitch: pitch)
                (Self.isBlackKey(pitch) ? NSColor(white: 0.10, alpha: 1) : NSColor(white: 0.14, alpha: 1)).setFill()
                NSRect(x: grid.minX, y: rowY, width: grid.width, height: rowHeight).fill()
                if pitch % 12 == 0 {
                    NSColor(white: 0.28, alpha: 1).setFill()
                    NSRect(x: grid.minX, y: rowY + rowHeight - 1, width: grid.width, height: 1).fill()
                }
            }
        }
        // Outside the clip is shaded.
        NSColor(white: 0, alpha: 0.28).setFill()
        let clipLeft = x(ofTick: clip.startTick)
        let clipRight = x(ofTick: clip.endTick)
        NSRect(x: grid.minX, y: grid.minY, width: max(0, clipLeft - grid.minX), height: grid.height).fill()
        NSRect(x: clipRight, y: grid.minY, width: max(0, grid.maxX - clipRight), height: grid.height).fill()
        drawEmptyRanges(besides: clip, in: grid)
        drawTimeLines(in: grid, map: map)

        let selection = controller.selection
        let font = NSFont.systemFont(ofSize: max(7, min(10, rowHeight - 3)), weight: .semibold)
        drawOtherClips(in: grid, font: font)
        for index in shownNotes(in: clip) {
            let noteRect = rect(ofNote: index, in: clip)
            guard noteRect.intersects(grid) else { continue }
            let note = clip.notes[index]
            let color = color(of: note, in: clip)
            drawNote(note, in: noteRect, color: color, alpha: note.isMuted ? 0.25 : 0.9,
                     isSelected: selection.contains(index), font: font)
        }
        if case .rubberBand(let start, let current, _) = drag {
            drawSelectionFrame(from: start, to: current)
        }
        NSGraphicsContext.restoreGraphicsState()

        drawRuler(map: map, clip: clip)
        if let drumLayout {
            drawDrumKeys(drumLayout, in: grid)
        } else {
            drawKeyboard(in: grid)
        }
        drawVelocityLane(clip: clip, map: map)
        drawPlayhead(projectState: projectState)
        drawNoteTip(clip: clip)
    }

    private func drawNote(_ note: MIDINote, in noteRect: NSRect, color: NSColor, alpha: CGFloat,
                          isSelected: Bool, font: NSFont) {
        let path = NSBezierPath(roundedRect: noteRect, xRadius: 2, yRadius: 2)
        color.withAlphaComponent(alpha).setFill()
        path.fill()
        (isSelected ? NSColor.white : color.shadow(withLevel: 0.4) ?? color).setStroke()
        path.lineWidth = isSelected ? 1.5 : 1
        path.stroke()
        if noteRect.width > 28 && rowHeight >= 10 {
            let name = (drumLayout?.hitName(ofPitch: Int(note.pitch)) ?? Self.noteName(Int(note.pitch))) as NSString
            name.draw(at: NSPoint(x: noteRect.minX + 3, y: noteRect.minY + (noteRect.height - font.pointSize) / 2 - 2),
                      withAttributes: [.font: font, .foregroundColor: NSColor.black.withAlphaComponent(0.8)])
        }
    }

    /// Plain, without the rows' stripes, where the track has no clip: told
    /// apart from the other clips' ranges, which keep them.
    private func drawEmptyRanges(besides clip: MIDIClip, in grid: NSRect) {
        NSColor(white: 0.055, alpha: 1).setFill()
        var left = grid.minX
        for covered in (controller.otherClips + [clip]).sorted(by: { $0.startTick < $1.startTick }) {
            let start = min(grid.maxX, x(ofTick: covered.startTick))
            if start > left {
                NSRect(x: left, y: grid.minY, width: start - left, height: grid.height).fill()
            }
            left = max(left, x(ofTick: covered.endTick))
        }
        if left < grid.maxX {
            NSRect(x: left, y: grid.minY, width: grid.maxX - left, height: grid.height).fill()
        }
    }

    /// The notes of the track's other clips where they play, grey: only to
    /// look at (a double-click there opens the clip).
    private func drawOtherClips(in grid: NSRect, font: NSFont) {
        drawnOtherClips = otherClipsState
        for other in controller.otherClips {
            guard x(ofTick: other.endTick) >= grid.minX, x(ofTick: other.startTick) <= grid.maxX else { continue }
            for note in other.audibleNotes {
                let start = other.timelineTick(ofContentTick: note.startTick)
                // Cut at the clip's end, as it sounds.
                let noteRect = rect(of: note, startTick: start, lengthTicks: min(note.lengthTicks, other.endTick - start))
                guard noteRect.intersects(grid) else { continue }
                drawNote(note, in: noteRect, color: Self.velocityColor(note.velocity, muted: true),
                         alpha: note.isMuted || other.isMuted ? 0.15 : 0.35, isSelected: false, font: font)
            }
        }
    }

    /// Where the other clips are and what they hold, to redraw when that
    /// changes (moved in the arranger, say).
    private var otherClipsState: [Int] {
        controller.otherClips.flatMap {
            [ObjectIdentifier($0).hashValue, $0.startTick, $0.lengthTicks, $0.contentOffsetTicks,
             $0.isMuted ? 1 : 0, $0.notes.count, $0.events.count]
        }
    }

    /// "F#2  Velocity 76" beside the pointer over a note (not while dragging;
    /// the dragged notes show their own changes).
    private func drawNoteTip(clip: MIDIClip) {
        guard case .none = drag, let index = hoveredNote, clip.notes.indices.contains(index) else { return }
        let note = clip.notes[index]
        let noteName = drumLayout?.fullName(ofPitch: Int(note.pitch)) ?? Self.noteName(Int(note.pitch))
        let text = String(localized: "\(noteName)  Velocity \(Int(note.velocity))") as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let size = text.size(withAttributes: attributes)
        var box = NSRect(x: hoverPoint.x + 12, y: hoverPoint.y + 14, width: size.width + 10, height: size.height + 4)
        // Kept inside the view.
        if box.maxX > bounds.maxX { box.origin.x = hoverPoint.x - box.width - 8 }
        if box.maxY > bounds.maxY { box.origin.y = hoverPoint.y - box.height - 8 }
        NSColor(white: 0.05, alpha: 0.9).setFill()
        NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3).fill()
        text.draw(at: NSPoint(x: box.minX + 5, y: box.minY + 2), withAttributes: attributes)
    }

    /// Bar, beat and grid lines across `rect`.
    private func drawTimeLines(in rect: NSRect, map: TempoMap) {
        let firstTick = max(0, tick(atX: rect.minX))
        let lastTick = tick(atX: rect.maxX) + 1
        let step = controller.gridTicks
        let showsGrid = CGFloat(step) * ppt >= 6
        var lineTick = map.gridLine(atOrBeforeTick: firstTick, step: step)
        while lineTick <= lastTick {
            let lineX = x(ofTick: lineTick)
            let shade: CGFloat
            let position = map.position(ofTick: lineTick)
            if position.beat == 0 && position.tick == 0 {
                shade = 0.42
            } else if position.tick == 0 {
                shade = 0.27
            } else if showsGrid {
                shade = 0.19
            } else {
                lineTick = map.gridLine(afterTick: lineTick, step: step)
                continue
            }
            NSColor(white: shade, alpha: 1).setFill()
            NSRect(x: lineX, y: rect.minY, width: 1, height: rect.height).fill()
            lineTick = map.gridLine(afterTick: lineTick, step: step)
        }
    }

    private func drawRuler(map: TempoMap, clip: MIDIClip) {
        let ruler = NSRect(x: keyWidth, y: 0, width: bounds.width - keyWidth, height: Self.rulerHeight)
        NSColor(calibratedRed: 0.15, green: 0.16, blue: 0.18, alpha: 1).setFill()
        ruler.fill()
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: ruler).addClip()
        // The clip's span.
        NSColor(white: 1, alpha: 0.1).setFill()
        NSRect(x: x(ofTick: clip.startTick), y: Self.rulerHeight - 5,
               width: CGFloat(clip.lengthTicks) * ppt, height: 5).fill()
        let font = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular)
        let firstTick = max(0, tick(atX: ruler.minX))
        let lastTick = tick(atX: ruler.maxX)
        // From the bar the view starts in, so its beats are all there.
        var next = map.beat(atOrAfterTick: map.barStart(atTick: firstTick))
        while next.tick <= lastTick {
            let position = next
            next = map.beat(after: position)
            guard next.tick >= firstTick else { continue }
            let pixelsPerBeat = CGFloat(position.meter.ticksPerBeat) * ppt
            let labelsBeats = pixelsPerBeat >= 40
            let lineX = x(ofTick: position.tick)
            let isBar = position.isBarStart
            guard isBar || pixelsPerBeat >= 8 else { continue }
            NSColor(white: isBar ? 0.6 : 0.35, alpha: 1).setFill()
            NSRect(x: lineX, y: isBar ? 4 : 12, width: 1, height: Self.rulerHeight - (isBar ? 4 : 12)).fill()
            if isBar || labelsBeats {
                let label = isBar ? "\(position.bar + 1)" : "\(position.bar + 1).\(position.beat + 1)"
                (label as NSString).draw(at: NSPoint(x: lineX + 3, y: 3), withAttributes: [
                    .font: isBar ? NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold) : font,
                    .foregroundColor: NSColor(white: isBar ? 0.9 : 0.55, alpha: 1),
                ])
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        NSColor(calibratedRed: 0.15, green: 0.16, blue: 0.18, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: keyWidth, height: Self.rulerHeight).fill()
    }

    private func drawKeyboard(in grid: NSRect) {
        let keys = NSRect(x: 0, y: grid.minY, width: keyWidth, height: grid.height)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: keys).addClip()
        let font = NSFont.systemFont(ofSize: 8, weight: .medium)
        for pitch in pitch(atY: grid.maxY)...pitch(atY: grid.minY) {
            let rowY = y(ofPitch: pitch)
            let isBlack = Self.isBlackKey(pitch)
            let held: Bool = {
                if case .keyboard(let heldPitch) = drag { return heldPitch == pitch }
                return false
            }()
            (held ? NSColor.systemOrange : isBlack ? NSColor(white: 0.12, alpha: 1) : NSColor(white: 0.92, alpha: 1)).setFill()
            NSRect(x: 0, y: rowY, width: isBlack ? keyWidth * 0.62 : keyWidth, height: rowHeight).fill()
            if !isBlack {
                NSColor(white: 0.55, alpha: 1).setFill()
                NSRect(x: 0, y: rowY + rowHeight - 0.5, width: keyWidth, height: 0.5).fill()
            }
            if pitch % 12 == 0 && rowHeight >= 8 {
                (Self.noteName(pitch) as NSString).draw(
                    at: NSPoint(x: keyWidth - 20, y: rowY + (rowHeight - 10) / 2),
                    withAttributes: [.font: font, .foregroundColor: NSColor(white: 0.25, alpha: 1)]
                )
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        NSColor(white: 0.3, alpha: 1).setFill()
        NSRect(x: keyWidth - 1, y: grid.minY, width: 1, height: grid.height).fill()
    }

    /// The rows on screen, or nil when none is.
    private func visibleRows(of layout: DrumRollLayout, in grid: NSRect) -> ClosedRange<Int>? {
        guard !layout.rows.isEmpty, isOnRow(y: grid.minY) else { return nil }
        return row(atY: grid.minY)...row(atY: grid.maxY)
    }

    /// The grid behind the notes: each drum in its own shade, a line between drums.
    private func drawDrumRows(_ layout: DrumRollLayout, in grid: NSRect) {
        guard let visible = visibleRows(of: layout, in: grid) else { return }
        for index in visible {
            let row = layout.rows[index]
            let rowY = y(ofRow: index)
            NSColor(white: row.group % 2 == 0 ? 0.15 : 0.115, alpha: 1).setFill()
            NSRect(x: grid.minX, y: rowY, width: grid.width, height: rowHeight).fill()
            NSColor(white: 0.19, alpha: 1).setFill()
            NSRect(x: grid.minX, y: rowY + rowHeight - 0.5, width: grid.width, height: 0.5).fill()
            if layout.groups[row.group].firstRow == index {
                NSColor(white: 0.38, alpha: 1).setFill()
                NSRect(x: grid.minX, y: rowY, width: grid.width, height: 1).fill()
            }
        }
    }

    /// The key column on a drum instrument: the drum's name (click: fold),
    /// then its hits with their note numbers (click: play).
    private func drawDrumKeys(_ layout: DrumRollLayout, in grid: NSRect) {
        let keys = NSRect(x: 0, y: grid.minY, width: keyWidth, height: grid.height)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: keys).addClip()
        NSColor(white: 0.1, alpha: 1).setFill()
        keys.fill()
        if let visible = visibleRows(of: layout, in: grid) {
            let heldPitch: Int? = {
                if case .keyboard(let pitch) = drag { return pitch }
                return nil
            }()
            let nameFont = NSFont.systemFont(ofSize: min(9, max(7, rowHeight - 3)), weight: .medium)
            let numberFont = NSFont.monospacedDigitSystemFont(ofSize: min(8, max(7, rowHeight - 3)), weight: .regular)
            let textTop = (rowHeight - nameFont.pointSize) / 2 - 2
            for index in visible {
                let row = layout.rows[index]
                let rowY = y(ofRow: index)
                let isHeld = heldPitch == row.pitch
                let shade: CGFloat = row.group % 2 == 0 ? 0.25 : 0.21
                (isHeld ? NSColor.systemOrange : NSColor(white: shade, alpha: 1)).setFill()
                NSRect(x: Self.drumNameWidth, y: rowY, width: keyWidth - Self.drumNameWidth, height: rowHeight).fill()
                NSColor(white: 0.13, alpha: 1).setFill()
                NSRect(x: Self.drumNameWidth, y: rowY + rowHeight - 0.5, width: keyWidth - Self.drumNameWidth, height: 0.5).fill()
                guard rowHeight >= 8 else { continue }
                let textWhite: CGFloat = isHeld ? 0.05 : row.isVariation ? 0.92 : 0.58
                (row.name as NSString).draw(
                    at: NSPoint(x: Self.drumNameWidth + 5, y: rowY + textTop),
                    withAttributes: [.font: nameFont, .foregroundColor: NSColor(white: textWhite, alpha: 1)]
                )
                let number = "\(row.pitch)" as NSString
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: numberFont, .foregroundColor: NSColor(white: isHeld ? 0.05 : 0.55, alpha: 1),
                ]
                number.draw(at: NSPoint(x: keyWidth - 5 - number.size(withAttributes: attributes).width, y: rowY + textTop + 0.5),
                            withAttributes: attributes)
            }
            let drumFont = NSFont.systemFont(ofSize: 10, weight: .bold)
            for (index, group) in layout.groups.enumerated()
            where group.firstRow <= visible.upperBound && group.firstRow + group.rowCount > visible.lowerBound {
                let top = y(ofRow: group.firstRow)
                let height = CGFloat(group.rowCount) * rowHeight
                NSColor(white: index % 2 == 0 ? 0.32 : 0.27, alpha: 1).setFill()
                NSRect(x: 0, y: top, width: Self.drumNameWidth, height: height).fill()
                NSColor(white: 0.45, alpha: 1).setFill()
                NSRect(x: 0, y: top, width: keyWidth, height: 1).fill()
                // The name stays in view while its drum is partly scrolled off.
                let lineHeight: CGFloat = 13
                let nameY = max(top, min(grid.minY, top + height - lineHeight))
                let title = "\(group.isFolded ? "▶" : "▼") \(group.name)" as NSString
                title.draw(in: NSRect(x: 4, y: nameY, width: Self.drumNameWidth - 5, height: lineHeight),
                           withAttributes: [.font: drumFont, .foregroundColor: NSColor(white: 0.95, alpha: 1)])
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        NSColor(white: 0.3, alpha: 1).setFill()
        NSRect(x: keyWidth - 1, y: grid.minY, width: 1, height: grid.height).fill()
    }

    private static func frame(from start: NSPoint, to end: NSPoint) -> NSRect {
        NSRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y))
    }

    private func drawSelectionFrame(from start: NSPoint, to end: NSPoint) {
        let band = Self.frame(from: start, to: end)
        NSColor(white: 1, alpha: 0.08).setFill()
        band.fill()
        NSColor(white: 1, alpha: 0.7).setStroke()
        NSBezierPath(rect: band).stroke()
    }

    private func drawVelocityLane(clip: MIDIClip, map: TempoMap) {
        let lane = velocityRect
        NSColor(calibratedRed: 0.11, green: 0.12, blue: 0.13, alpha: 1).setFill()
        NSRect(x: 0, y: lane.minY - Self.laneTabHeight, width: bounds.width, height: Self.laneTabHeight).fill()
        drawLaneTabs()
        NSColor(calibratedRed: 0.07, green: 0.08, blue: 0.09, alpha: 1).setFill()
        lane.fill()
        guard controller.lane == .velocity else {
            drawControllerLane(clip: clip, map: map)
            return
        }
        let labelFont = NSFont.monospacedDigitSystemFont(ofSize: 8, weight: .regular)
        for (value, label) in [(127, "127"), (64, "64"), (0, "0")] {
            let lineY = lane.maxY - CGFloat(value) / 127 * max(1, lane.height - 4) - 2
            (label as NSString).draw(at: NSPoint(x: keyWidth - 22, y: lineY - 5),
                                     withAttributes: [.font: labelFont, .foregroundColor: NSColor(white: 0.5, alpha: 1)])
            NSColor(white: 0.18, alpha: 1).setFill()
            NSRect(x: lane.minX, y: lineY, width: lane.width, height: 0.5).fill()
        }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: lane).addClip()
        drawTimeLines(in: lane, map: map)
        let selection = controller.selection
        for index in shownNotes(in: clip) {
            let note = clip.notes[index]
            let barX = x(ofTick: clip.timelineTick(ofContentTick: note.startTick))
            guard barX >= lane.minX - 4, barX <= lane.maxX + 4 else { continue }
            let height = CGFloat(note.velocity) / 127 * max(1, lane.height - 4)
            let color = color(of: note, in: clip)
            (selection.contains(index) ? NSColor.white : color).setFill()
            NSRect(x: barX, y: lane.maxY - 2 - height, width: 2, height: height).fill()
            NSBezierPath(ovalIn: NSRect(x: barX - 2, y: lane.maxY - 2 - height - 2, width: 6, height: 4)).fill()
        }
        if case .velocityNote(let index, _, _) = drag, clip.notes.indices.contains(index) {
            let note = clip.notes[index]
            let dot = velocityDotCenter(of: note, in: clip)
            let text = String(localized: "Velocity \(Int(note.velocity))") as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold),
                .foregroundColor: NSColor.white
            ]
            let size = text.size(withAttributes: attributes)
            var origin = NSPoint(x: dot.x + 8, y: dot.y - size.height / 2)
            if origin.x + size.width > lane.maxX - 2 { origin.x = dot.x - 8 - size.width }
            origin.y = max(lane.minY + 1, min(lane.maxY - size.height - 1, origin.y))
            NSColor(white: 0, alpha: 0.7).setFill()
            NSBezierPath(roundedRect: NSRect(origin: origin, size: size).insetBy(dx: -3, dy: -1),
                         xRadius: 3, yRadius: 3).fill()
            text.draw(at: origin, withAttributes: attributes)
        }
        if case .velocityBand(let start, let current, _) = drag {
            drawSelectionFrame(from: start, to: current)
        }
        if case .velocityLine(let startX, let startValue, let current, _) = drag {
            let line = NSBezierPath()
            line.move(to: NSPoint(x: startX, y: lane.maxY - 2 - CGFloat(startValue) / 127 * max(1, lane.height - 4)))
            line.line(to: NSPoint(x: current.x, y: lane.maxY - 2 - CGFloat(velocity(atY: current.y)) / 127 * max(1, lane.height - 4)))
            NSColor.white.setStroke()
            line.lineWidth = 1.5
            line.stroke()
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    // MARK: Controller lanes

    /// The tab row's places: the three-line tab, then the lanes' tabs. When
    /// they do not all fit, they scroll between it and two arrow buttons.
    private struct LaneTabLayout {
        var menu: NSRect
        var tabs: [(lane: PianoRollController.Lane, title: String, rect: NSRect)]
        /// Where tabs are drawn and clicked.
        var strip: NSRect
        /// Scroll buttons, when the tabs do not fit.
        var arrows: (left: NSRect, right: NSRect)?
        var maximumScroll: CGFloat
        /// The empty rest of the row: dragged to change the lane's height.
        var handle: NSRect
    }

    private var laneTabLayout: LaneTabLayout {
        let row = NSRect(x: 0, y: velocityRect.minY - Self.laneTabHeight, width: bounds.width, height: Self.laneTabHeight)
        let top = row.minY + 2
        let height = Self.laneTabHeight - 4
        let menu = NSRect(x: keyWidth + 4, y: top, width: 20, height: height)
        let tabs = controller.laneTabs.map { lane in
            let title = (controller.usedLanes.contains(lane) ? "＊" : "") + lane.title
            return (lane: lane, title: title, width: laneTabWidth(title))
        }
        let left = menu.maxX + 4
        let total = tabs.reduce(0) { $0 + $1.width + 2 }
        let arrowWidth: CGFloat = 16
        let handleWidth: CGFloat = 40
        let fits = left + total + handleWidth <= row.maxX
        let stripWidth = fits ? total : max(0, row.maxX - handleWidth - 2 * arrowWidth - 4 - left)
        let maximumScroll = max(0, total - stripWidth)
        var x = left - max(0, min(maximumScroll, laneTabScroll))
        let rects = tabs.map { tab in
            defer { x += tab.width + 2 }
            return (lane: tab.lane, title: tab.title, rect: NSRect(x: x, y: top, width: tab.width, height: height))
        }
        let strip = NSRect(x: left, y: row.minY, width: stripWidth, height: row.height)
        let arrows = fits ? nil : (
            left: NSRect(x: strip.maxX + 2, y: top, width: arrowWidth, height: height),
            right: NSRect(x: strip.maxX + 2 + arrowWidth, y: top, width: arrowWidth, height: height)
        )
        let handleLeft = (arrows?.right.maxX ?? strip.maxX) + 2
        return LaneTabLayout(
            menu: menu, tabs: rects, strip: strip, arrows: arrows, maximumScroll: maximumScroll,
            handle: NSRect(x: handleLeft, y: row.minY, width: max(0, row.maxX - handleLeft), height: row.height)
        )
    }

    private func laneTabWidth(_ title: String) -> CGFloat {
        if let width = laneTabWidths[title] { return width }
        let width = ceil((title as NSString).size(withAttributes: [.font: Self.laneTabFont]).width) + 14
        laneTabWidths[title] = width
        return width
    }

    private func scrollLaneTabs(by distance: CGFloat) {
        let maximum = laneTabLayout.maximumScroll
        laneTabScroll = max(0, min(maximum, max(0, min(maximum, laneTabScroll)) + distance))
        needsDisplay = true
    }

    /// A click on the tab row; false on its empty part.
    private func laneTabMouseDown(at point: NSPoint) -> Bool {
        let layout = laneTabLayout
        if layout.menu.insetBy(dx: -2, dy: -2).contains(point) {
            controller.isShowingLaneSetup = true
            return true
        }
        if let arrows = layout.arrows {
            let step = max(40, layout.strip.width * 0.7)
            if arrows.left.contains(point) { scrollLaneTabs(by: -step); return true }
            if arrows.right.contains(point) { scrollLaneTabs(by: step); return true }
        }
        guard layout.strip.contains(point), let tab = layout.tabs.first(where: { $0.rect.contains(point) }) else { return false }
        controller.lane = tab.lane
        // A tab cut off at an edge comes into view.
        if tab.rect.minX < layout.strip.minX {
            scrollLaneTabs(by: tab.rect.minX - layout.strip.minX)
        } else if tab.rect.maxX > layout.strip.maxX {
            scrollLaneTabs(by: tab.rect.maxX - layout.strip.maxX)
        }
        needsDisplay = true
        return true
    }

    /// Drawn like the bottom panel's Mixer / Piano Roll tabs.
    private func drawLaneTabs() {
        let layout = laneTabLayout
        NSColor(white: 1, alpha: 0.6).setFill()
        for line in 0..<3 {
            NSRect(x: layout.menu.minX + 4, y: layout.menu.minY + 3 + CGFloat(line) * 3.5, width: 12, height: 1.5).fill()
        }
        func draw(_ title: String, in rect: NSRect, alpha: CGFloat) {
            let attributes: [NSAttributedString.Key: Any] = [
                .font: Self.laneTabFont, .foregroundColor: NSColor(white: 1, alpha: alpha),
            ]
            let size = (title as NSString).size(withAttributes: attributes)
            (title as NSString).draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
                                     withAttributes: attributes)
        }
        if let arrows = layout.arrows {
            draw("◀", in: arrows.left, alpha: laneTabScroll > 0 ? 0.8 : 0.2)
            draw("▶", in: arrows.right, alpha: laneTabScroll < layout.maximumScroll ? 0.8 : 0.2)
        }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: layout.strip).addClip()
        for tab in layout.tabs where tab.rect.intersects(layout.strip) {
            let isSelected = tab.lane == controller.lane
            if isSelected {
                NSColor(white: 1, alpha: 0.14).setFill()
                NSBezierPath(roundedRect: tab.rect, xRadius: 3, yRadius: 3).fill()
            }
            draw(tab.title, in: tab.rect, alpha: isSelected ? 0.95 : 0.45)
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    private static func laneColor(_ lane: PianoRollController.Lane) -> NSColor {
        switch lane {
        case .velocity, .pitchBend: return .systemOrange
        case .aftertouch: return .systemGreen
        case .control: return lane.isSwitch ? .systemPurple : .systemTeal
        }
    }

    private func laneY(ofValue value: Int) -> CGFloat {
        let lane = velocityRect
        return lane.maxY - 2 - CGFloat(value) / CGFloat(controller.lane.maximum) * max(1, lane.height - 4)
    }

    /// The value at `y`; pitch bend snaps to the centre near it.
    private func laneValue(atY y: CGFloat) -> Int {
        let lane = velocityRect
        let kind = controller.lane
        if kind == .pitchBend, abs(y - laneY(ofValue: kind.restingValue)) <= 3 { return kind.restingValue }
        let value = Int(((lane.maxY - 2 - y) / max(1, lane.height - 4) * CGFloat(kind.maximum)).rounded())
        return max(0, min(kind.maximum, value))
    }

    /// Content tick at `x`, kept inside the clip's visible part.
    private func contentTick(atX x: CGFloat, in clip: MIDIClip) -> Int {
        let tick = self.tick(atX: x) - clip.startTick + clip.contentOffsetTicks
        return max(clip.contentOffsetTicks, min(clip.contentOffsetTicks + clip.lengthTicks - 1, tick))
    }

    /// The lane's events in the clip's visible part, in time order, with
    /// their index in `clip.events`.
    private func laneEvents(in clip: MIDIClip) -> [(index: Int, event: MIDIChannelEvent)] {
        let range = clip.contentOffsetTicks..<(clip.contentOffsetTicks + clip.lengthTicks)
        let kind = controller.lane
        return clip.events.enumerated()
            .filter { kind.shows($0.element) && range.contains($0.element.tick) }
            .map { (index: $0.offset, event: $0.element) }
            .sorted { ($0.event.tick, $0.index) < ($1.event.tick, $1.index) }
    }

    /// The lane's events a trim or split hides before and behind the clip.
    private func hiddenLaneEvents(in clip: MIDIClip) -> (before: [(index: Int, event: MIDIChannelEvent)],
                                                         after: [(index: Int, event: MIDIChannelEvent)]) {
        let start = clip.contentOffsetTicks
        let end = start + clip.lengthTicks
        let kind = controller.lane
        let hidden = clip.events.enumerated()
            .filter { kind.shows($0.element) && ($0.element.tick < start || $0.element.tick >= end) }
            .map { (index: $0.offset, event: $0.element) }
            .sorted { ($0.event.tick, $0.index) < ($1.event.tick, $1.index) }
        return (hidden.filter { $0.event.tick < start }, hidden.filter { $0.event.tick >= end })
    }

    /// Channel of new events: the lane's existing ones, else the notes'.
    private func laneChannel(in clip: MIDIClip) -> UInt8 {
        clip.events.first(where: controller.lane.shows)?.channel ?? clip.notes.first?.channel ?? 0
    }

    /// A dot at each event joined by lines (by steps on a pedal's or
    /// switch's lane, which is on or off); after the last, a fainter line
    /// holds its value to the clip's end.
    private func drawControllerLane(clip: MIDIClip, map: TempoMap) {
        let lane = velocityRect
        let kind = controller.lane
        let labelFont = NSFont.monospacedDigitSystemFont(ofSize: 8, weight: .regular)
        let marks: [(Int, String)] = kind == .pitchBend
            ? [(kind.maximum, "+8191"), (kind.restingValue, "0"), (0, "−8192")]
            : [(127, "127"), (64, "64"), (0, "0")]
        for (value, label) in marks {
            let lineY = laneY(ofValue: value)
            let attributes: [NSAttributedString.Key: Any] = [.font: labelFont, .foregroundColor: NSColor(white: 0.5, alpha: 1)]
            let width = (label as NSString).size(withAttributes: attributes).width
            (label as NSString).draw(at: NSPoint(x: keyWidth - 4 - width, y: lineY - 5), withAttributes: attributes)
            let isCentre = kind == .pitchBend && value == kind.restingValue
            NSColor(white: isCentre ? 0.32 : 0.18, alpha: 1).setFill()
            NSRect(x: lane.minX, y: lineY, width: lane.width, height: isCentre ? 1 : 0.5).fill()
        }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: lane).addClip()
        drawTimeLines(in: lane, map: map)
        // The track's other clips first, grey and under the open clip's graph
        // (only to see: clicks and frames do not take their dots).
        for other in controller.otherClips {
            guard x(ofTick: other.endTick) >= lane.minX, x(ofTick: other.startTick) <= lane.maxX else { continue }
            drawLaneGraph(laneEvents(in: other), of: other, holdEnd: other.endTick,
                          color: NSColor(white: 0.62, alpha: other.isMuted ? 0.25 : 0.6))
        }
        // What the open clip's edges hide, dashed: it is not played, and
        // comes back when the clip is made longer.
        let hidden = hiddenLaneEvents(in: clip)
        let hiddenColor = NSColor(white: 0.62, alpha: 0.4)
        drawLaneGraph(hidden.before, of: clip, holdEnd: clip.startTick, color: hiddenColor, isDashed: true)
        drawLaneGraph(hidden.after, of: clip, holdEnd: nil, color: hiddenColor, isDashed: true)
        drawLaneGraph(laneEvents(in: clip), of: clip, holdEnd: clip.endTick, color: Self.laneColor(kind),
                      selected: controller.selectedLanePoints)
        if case .laneBand(let start, let current, _) = drag {
            drawSelectionFrame(from: start, to: current)
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    /// A graph of `clip`'s events in the lane in view, at their place on the
    /// timeline; the last value is held to `holdEnd` (timeline ticks).
    private func drawLaneGraph(_ events: [(index: Int, event: MIDIChannelEvent)], of clip: MIDIClip, holdEnd: Int?,
                               color: NSColor, isDashed: Bool = false, selected: Set<Int> = []) {
        let lane = velocityRect
        let kind = controller.lane
        let points = events.map { lanePointCenter(of: $0.event, in: clip) }
        if let first = points.first, let last = points.last {
            let line = NSBezierPath()
            line.move(to: first)
            for point in points.dropFirst() {
                if kind.isSwitch { line.line(to: NSPoint(x: point.x, y: line.currentPoint.y)) }
                line.line(to: point)
            }
            line.lineWidth = isDashed ? 1 : 1.5
            if isDashed { line.setLineDash([3, 3], count: 2, phase: 0) }
            color.setStroke()
            line.stroke()
            if let holdEnd {
                let hold = NSBezierPath()
                hold.move(to: last)
                hold.line(to: NSPoint(x: x(ofTick: holdEnd), y: last.y))
                hold.lineWidth = 1
                if isDashed { hold.setLineDash([3, 3], count: 2, phase: 0) }
                color.withAlphaComponent(color.alphaComponent * 0.4).setStroke()
                hold.stroke()
            }
        }
        for (item, point) in zip(events, points) where point.x >= lane.minX - 4 && point.x <= lane.maxX + 4 {
            let isSelected = selected.contains(item.index)
            let radius: CGFloat = isSelected ? 3.5 : 2.5
            (isSelected ? NSColor.white : color).setFill()
            NSBezierPath(ovalIn: NSRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)).fill()
        }
    }

    /// What a frame drawn in the lane takes in: a dot's size more, and up to
    /// the lane's edge when it comes near it, for the dots at the top and at 0
    /// lie on the edges. A pedal's dots are mostly there, so on its lane a
    /// quarter of the height is near: a frame across the middle takes both,
    /// one in the upper or lower half only the ons or the offs.
    private func laneBandReach(_ frame: NSRect) -> NSRect {
        let lane = velocityRect
        let near = controller.lane.isSwitch ? lane.height / 4 + 2 : 8
        let top = frame.minY <= lane.minY + near ? min(frame.minY, lane.minY) : frame.minY
        let bottom = frame.maxY >= lane.maxY - near ? max(frame.maxY, lane.maxY) : frame.maxY
        return NSRect(x: frame.minX, y: top, width: frame.width, height: bottom - top).insetBy(dx: -3, dy: -3)
    }

    /// Where a lane event's dot is drawn.
    private func lanePointCenter(of event: MIDIChannelEvent, in clip: MIDIClip) -> NSPoint {
        NSPoint(x: x(ofTick: clip.timelineTick(ofContentTick: event.tick)), y: laneY(ofValue: controller.lane.value(of: event)))
    }

    private func controllerLaneMouseDown(at point: NSPoint, option: Bool, shift: Bool, in clip: MIDIClip) {
        let start = (tick: contentTick(atX: point.x, in: clip), value: laneValue(atY: point.y))
        // On a pedal's lane the pencil draws off and on; with Option, and
        // with the arrow, any value (half pedal).
        switch controller.tool {
        case .arrow:
            guard let index = laneEvent(near: point, in: clip) else {
                let base = shift ? controller.selectedLanePoints : []
                controller.selectedLanePoints = base
                drag = .laneBand(start: point, current: point, base: base)
                break
            }
            if shift {
                controller.selectedLanePoints.formSymmetricDifference([index])
                break
            }
            if !controller.selectedLanePoints.contains(index) { controller.selectedLanePoints = [index] }
            controller.beginEdit()
            drag = .lanePoints(anchor: index, targets: controller.selectedLanePoints, events: clip.events, start: point, movesTime: nil)
        case .pencil:
            controller.beginEdit()
            let originals = clip.events
            setLaneLine(from: start, to: start, over: originals, allowsHalfPedal: option, in: clip)
            drag = option ? .laneLine(start: start, originals: originals) : .laneDraw(last: start)
        case .eraser:
            controller.beginEdit()
            eraseLaneEvents(fromX: point.x, toX: point.x, in: clip)
            drag = .laneErase(lastX: point.x)
        }
        needsDisplay = true
    }

    /// The lane's event whose dot is under `point`, nearest first.
    private func laneEvent(near point: NSPoint, in clip: MIDIClip) -> Int? {
        return laneEvents(in: clip)
            .map { item -> (index: Int, distance: CGFloat) in
                let dot = lanePointCenter(of: item.event, in: clip)
                let dx = dot.x - point.x
                let dy = dot.y - point.y
                return (item.index, abs(dx) <= 5 && abs(dy) <= 6 ? hypot(dx, dy) : .infinity)
            }
            .filter { $0.distance.isFinite }
            .min { $0.distance < $1.distance }?.index
    }

    /// Replaces the lane's events (of its channel) between the two content
    /// ticks with a straight line, an event every 3 points of width. On a
    /// pedal's or switch's lane the values are 0 (the lower half) and 127,
    /// with an event only where the line changes them, unless
    /// `allowsHalfPedal`.
    private func setLaneLine(from: (tick: Int, value: Int), to: (tick: Int, value: Int),
                             over events: [MIDIChannelEvent], allowsHalfPedal: Bool = false, in clip: MIDIClip) {
        let kind = controller.lane
        let channel = laneChannel(in: clip)
        let low = min(from.tick, to.tick)
        let high = max(from.tick, to.tick)
        var result = events.filter { !(kind.shows($0) && $0.channel == channel && (low...high).contains($0.tick)) }
        let step = max(1, Int((3 / ppt).rounded()))
        var tick = low
        // The value a switch has where the line comes to.
        let isOnOff = kind.isSwitch && !allowsHalfPedal
        var switchValue = low == high ? nil : result.filter { kind.shows($0) && $0.channel == channel && $0.tick < low }
            .max { $0.tick < $1.tick }.map(kind.value)
        while true {
            let amount = to.tick == from.tick ? 1 : Double(tick - from.tick) / Double(to.tick - from.tick)
            var value = Int((Double(from.value) + Double(to.value - from.value) * max(0, min(1, amount))).rounded())
            var isChange = true
            if isOnOff {
                value = value >= 64 ? 127 : 0
                isChange = switchValue != value
                switchValue = value
            }
            if isChange, let event = kind.event(tick: tick, value: value, channel: channel) {
                result.append(event)
            }
            guard tick < high else { break }
            tick = min(high, tick + step)
        }
        // Stable, so events at the same tick keep their order.
        clip.events = result.enumerated()
            .sorted { ($0.element.tick, $0.offset) < ($1.element.tick, $1.offset) }
            .map(\.element)
    }

    /// Removes the lane's events whose dots lie between the two x positions.
    private func eraseLaneEvents(fromX: CGFloat, toX: CGFloat, in clip: MIDIClip) {
        let low = min(fromX, toX) - 3
        let high = max(fromX, toX) + 3
        let removed = Set(laneEvents(in: clip).filter { item in
            let eventX = x(ofTick: clip.timelineTick(ofContentTick: item.event.tick))
            return eventX >= low && eventX <= high
        }.map(\.index))
        guard !removed.isEmpty else { return }
        clip.events = clip.events.enumerated().filter { !removed.contains($0.offset) }.map(\.element)
    }

    private var playheadTick: Int? {
        guard let engine = projectState?.audioEngine else { return nil }
        return engine.tempoMap.tick(atSeconds: engine.currentTime)
    }

    private var playheadColor: NSColor {
        guard let engine = projectState?.audioEngine else { return .systemOrange }
        return engine.isRecording ? .systemRed : engine.isPlaying ? .systemGreen : .systemOrange
    }

    private func drawPlayhead(projectState: ProjectState) {
        guard let tick = playheadTick else { return }
        let lineX = x(ofTick: tick)
        lastPlayheadX = lineX
        guard lineX >= keyWidth, lineX <= bounds.maxX else { return }
        playheadColor.setFill()
        NSRect(x: lineX, y: 0, width: 1, height: bounds.height).fill()
        let marker = NSBezierPath()
        marker.move(to: NSPoint(x: lineX - 5, y: 0))
        marker.line(to: NSPoint(x: lineX + 5, y: 0))
        marker.line(to: NSPoint(x: lineX, y: 7))
        marker.close()
        marker.fill()
    }

    /// The tempo map of the last drawing: a change redraws.
    private var drawnTempoMap: TempoMap?
    /// The other clips as last drawn.
    private var drawnOtherClips: [Int] = []

    func startPlayheadTimer() {
        playheadTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            onMainThread {
                guard let self, let tick = self.playheadTick else { return }
                if self.followArranger() || self.drawnTempoMap != self.projectState?.tempoMap
                    || self.drawnOtherClips != self.otherClipsState {
                    self.needsDisplay = true
                } else if let chordTones = self.chordTones, chordTones.chords != self.projectState?.chordTrack?.chords {
                    // A chord was changed, here or in the track view.
                    self.needsDisplay = true
                } else if abs(self.x(ofTick: tick) - self.lastPlayheadX) >= 0.5 {
                    self.needsDisplay = true
                }
                self.controller.chordLane?.showPlayhead(atTick: tick, color: self.playheadColor)
            }
        }
    }

    /// While following: the arranger's visible span across the grid's
    /// width. True when the view moved.
    private func followArranger() -> Bool {
        guard controller.followsArranger, let projectState else { return false }
        let map = projectState.tempoMap
        let visibleSeconds = Double(projectState.timelineViewportWidth) / Double(max(0.001, projectState.pixelsPerSecond))
        // The beats at both edges are the arranger's.
        let newScroll = map.ticks(atSeconds: projectState.timelineScrollTime)
        let visibleTicks = max(1, map.ticks(atSeconds: projectState.timelineScrollTime + visibleSeconds) - newScroll)
        let newPPT = min(PianoRollController.zoomRange.upperBound,
                         max(PianoRollController.zoomRange.lowerBound, Double(gridRect.width) / visibleTicks))
        guard abs(newPPT - controller.pixelsPerTick) > 1e-9 || abs(newScroll - scrollTick) >= 0.5 else { return false }
        if abs(newPPT - controller.pixelsPerTick) > 1e-9 {
            controller.pixelsPerTick = newPPT
        }
        scrollTick = newScroll
        updateScroller()
        return true
    }

    func stopPlayheadTimer() {
        playheadTimer?.invalidate()
        playheadTimer = nil
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
        }
        outsideClickMonitor = nil
        controller.hasKeyFocus = false
    }

    // MARK: Mouse

    private var isLocked: Bool { projectState?.audioEngine.isRecording ?? true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect, .cursorUpdate],
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        updateCursor(at: point)
        updateHover(at: point)
    }

    override func mouseExited(with event: NSEvent) {
        updateHover(at: nil)
    }

    private func updateHover(at point: NSPoint?) {
        let index = point.flatMap { note(at: $0)?.index }
        guard index != hoveredNote || (index != nil && point != hoverPoint) else { return }
        hoveredNote = index
        if let point { hoverPoint = point }
        needsDisplay = true
    }

    override func cursorUpdate(with event: NSEvent) {
        updateCursor(at: convert(event.locationInWindow, from: nil))
    }

    private func updateCursor(at point: NSPoint) {
        if controller.clip != nil, laneTabLayout.handle.contains(point) {
            NSCursor.resizeUpDown.set()
            return
        }
        if controller.lane == .velocity, velocityRect.contains(point) {
            if let clip, !isLocked, velocityDot(at: point, in: clip) != nil {
                NSCursor.resizeUpDown.set()
            } else {
                NSCursor.arrow.set()
            }
            return
        }
        if controller.lane != .velocity, velocityRect.contains(point) {
            switch controller.tool {
            case .arrow:
                if let clip, !isLocked, laneEvent(near: point, in: clip) != nil {
                    NSCursor.openHand.set()
                } else {
                    NSCursor.arrow.set()
                }
            case .pencil: NSCursor.crosshair.set()
            case .eraser: NSCursor.pointingHand.set()
            }
            return
        }
        guard gridRect.contains(point) else {
            NSCursor.arrow.set()
            return
        }
        switch controller.tool {
        case .arrow:
            if let hit = note(at: point), hit.edge != 0 {
                NSCursor.resizeLeftRight.set()
            } else {
                NSCursor.arrow.set()
            }
        case .pencil:
            NSCursor.crosshair.set()
        case .eraser:
            NSCursor.pointingHand.set()
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        if controller.clip != nil, laneTabMouseDown(at: point) { return }
        if controller.clip != nil, laneTabLayout.handle.contains(point) {
            drag = .laneHeight(startY: point.y, startHeight: velocityHeight)
            return
        }
        // Folding changes the view only, so it also works on a locked track.
        if let drumLayout, controller.clip != nil, point.x < Self.drumNameWidth, gridRect.minY...gridRect.maxY ~= point.y {
            if isOnRow(y: point.y) {
                let group = drumLayout.groups[drumLayout.rows[row(atY: point.y)].group]
                controller.toggleDrumFolded(group.id)
                refreshDrumLayout()
                clampScroll()
                needsDisplay = true
            }
            return
        }
        guard let clip, !isLocked else { return }
        let shift = event.modifierFlags.contains(.shift)

        if point.y < Self.rulerHeight, point.x >= keyWidth {
            drag = .ruler
            locatePlayhead(atX: point.x)
            return
        }
        if point.x < keyWidth, gridRect.minY...gridRect.maxY ~= point.y {
            guard isOnRow(y: point.y) else { return }
            let pitch = pitch(atY: point.y)
            drag = .keyboard(pitch: pitch)
            controller.startAudition(pitch: pitch, velocity: controller.defaultVelocity)
            needsDisplay = true
            return
        }
        if velocityRect.contains(point), controller.lane != .velocity {
            controllerLaneMouseDown(at: point, option: event.modifierFlags.contains(.option), shift: shift, in: clip)
            return
        }
        if velocityRect.contains(point) {
            if !event.modifierFlags.contains(.option), let index = velocityDot(at: point, in: clip) {
                let targets = controller.selection.contains(index) ? controller.validSelection(in: clip) : [index]
                controller.beginEdit()
                drag = .velocityNote(index: index, startY: point.y, originals: Dictionary(uniqueKeysWithValues: targets.map { ($0, clip.notes[$0].velocity) }))
                startVelocityAudition(pitch: Int(clip.notes[index].pitch))
                needsDisplay = true
                return
            }
            // Beside the dots the arrow selects; the pencil sets velocities.
            if controller.tool == .arrow, !event.modifierFlags.contains(.option) {
                drag = .velocityBand(start: point, current: point, base: shift ? controller.selection : [])
                if !shift { controller.selection = [] }
                needsDisplay = true
                return
            }
            controller.beginEdit()
            let value = velocity(atY: point.y)
            if event.modifierFlags.contains(.option) {
                let originals = Dictionary(uniqueKeysWithValues: velocityTargets(in: clip).map { ($0, clip.notes[$0].velocity) })
                drag = .velocityLine(startX: point.x, startValue: value, current: point, originals: originals)
                return
            }
            setVelocity(near: point.x, to: value, in: clip)
            drag = .velocity(lastX: point.x, lastValue: value)
            return
        }
        guard gridRect.contains(point) else { return }
        let hit = note(at: point)
        let mouseTick = tick(atX: point.x)

        switch controller.tool {
        case .arrow:
            if let hit {
                if shift {
                    toggleSelection(hit.index)
                    return
                }
                if !controller.selection.contains(hit.index) {
                    controller.selection = [hit.index]
                }
                controller.beginEdit()
                if event.modifierFlags.contains(.option) {
                    duplicateSelectionInPlace(clip)
                }
                let originals = Dictionary(uniqueKeysWithValues: controller.validSelection(in: clip).map { ($0, clip.notes[$0]) })
                let note = clip.notes[hit.index]
                controller.audition(pitch: Int(note.pitch), velocity: Int(note.velocity))
                switch hit.edge {
                case 1: drag = .resizeEnd(anchor: hit.index, originals: originals, startTick: mouseTick)
                case -1: drag = .resizeStart(anchor: hit.index, originals: originals, startTick: mouseTick)
                default:
                    drag = .move(anchor: hit.index, originals: originals, startTick: mouseTick,
                                 startPitch: pitch(atY: point.y), startRow: row(atY: point.y), lastPitchDelta: 0)
                }
            } else if event.clickCount == 2 {
                // Outside the clip (shaded): the track's clip there, or a new
                // one, as a double-click on the arranger's lane.
                if mouseTick < clip.startTick || mouseTick >= clip.endTick,
                   let projectState, let track = controller.track {
                    drag = .none
                    projectState.openOrCreateMIDIClip(trackId: track.id, atTick: mouseTick)
                    return
                }
                addNote(at: point, in: clip)
            } else {
                drag = .rubberBand(start: point, current: point, base: shift ? controller.selection : [])
                if !shift { controller.selection = [] }
            }
        case .pencil:
            // On a note too: the new note may overlap it.
            addNote(at: point, in: clip)
        case .eraser:
            controller.beginEdit()
            drag = .erase
            if let hit { controller.deleteNotes([hit.index]) }
        }
        needsDisplay = true
    }

    /// Pencil or double-click: a note of the grid length on the grid; the
    /// drag that follows sets its length.
    private func addNote(at point: NSPoint, in clip: MIDIClip) {
        guard isOnRow(y: point.y) else { return }
        controller.beginEdit()
        let start = controller.snappedDown(tick(atX: point.x))
        let pitch = pitch(atY: point.y)
        guard let index = controller.addNote(atTimelineTick: start, pitch: pitch, lengthTicks: controller.gridTicks) else { return }
        controller.selection = [index]
        controller.audition(pitch: pitch, velocity: controller.defaultVelocity)
        drag = .resizeEnd(anchor: index, originals: [index: clip.notes[index]], startTick: start + controller.gridTicks)
    }

    private func toggleSelection(_ index: Int) {
        if controller.selection.contains(index) {
            controller.selection.remove(index)
        } else {
            controller.selection.insert(index)
        }
    }

    /// Option-drag: copies of the selected notes stay where they are while
    /// the originals move.
    private func duplicateSelectionInPlace(_ clip: MIDIClip) {
        clip.notes += controller.validSelection(in: clip).map { clip.notes[$0] }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let clip else { return }
        let point = convert(event.locationInWindow, from: nil)
        let mouseTick = tick(atX: point.x)
        switch drag {
        case .none, .keyboard:
            break
        case .laneHeight(let startY, let startHeight):
            let range = PianoRollController.laneHeightRange
            let height = min(range.upperBound, max(range.lowerBound, Double(startHeight + startY - point.y)))
            if height != controller.laneHeight { controller.laneHeight = height }
            clampScroll()
        case .ruler:
            locatePlayhead(atX: point.x)
        case .move(let anchor, let originals, let startTick, let startPitch, let startRow, let lastPitchDelta):
            guard let anchorNote = originals[anchor] else { return }
            let anchorStart = clip.timelineTick(ofContentTick: anchorNote.startTick)
            let earliest = originals.values.map { clip.timelineTick(ofContentTick: $0.startTick) }.min() ?? 0
            let tickDelta = max(-earliest, controller.snapped(anchorStart + mouseTick - startTick) - anchorStart)
            if let drumLayout {
                // By rows. A note that stays on its row keeps its pitch (on a
                // folded drum, the row holds several).
                let rows = originals.values.map { drumLayout.row(ofPitch: Int($0.pitch)) }
                let rowDelta = max(-(rows.min() ?? 0), min(drumLayout.rows.count - 1 - (rows.max() ?? 0), row(atY: point.y) - startRow))
                func moved(_ original: MIDINote) -> UInt8 {
                    rowDelta == 0 ? original.pitch : UInt8(drumLayout.rows[drumLayout.row(ofPitch: Int(original.pitch)) + rowDelta].pitch)
                }
                var notes = clip.notes
                for (index, original) in originals where notes.indices.contains(index) {
                    notes[index].startTick = original.startTick + tickDelta
                    notes[index].pitch = moved(original)
                }
                clip.notes = notes
                if rowDelta != lastPitchDelta {
                    controller.audition(pitch: Int(moved(anchorNote)), velocity: Int(anchorNote.velocity))
                    drag = .move(anchor: anchor, originals: originals, startTick: startTick,
                                 startPitch: startPitch, startRow: startRow, lastPitchDelta: rowDelta)
                }
                break
            }
            let pitches = originals.values.map { Int($0.pitch) }
            let pitchDelta = max(-(pitches.min() ?? 0), min(127 - (pitches.max() ?? 127), pitch(atY: point.y) - startPitch))
            var notes = clip.notes
            for (index, original) in originals where notes.indices.contains(index) {
                notes[index].startTick = original.startTick + tickDelta
                notes[index].pitch = UInt8(Int(original.pitch) + pitchDelta)
            }
            clip.notes = notes
            if pitchDelta != lastPitchDelta {
                controller.audition(pitch: Int(anchorNote.pitch) + pitchDelta, velocity: Int(anchorNote.velocity))
                drag = .move(anchor: anchor, originals: originals, startTick: startTick,
                             startPitch: startPitch, startRow: startRow, lastPitchDelta: pitchDelta)
            }
        case .resizeEnd(let anchor, let originals, let startTick):
            guard let anchorNote = originals[anchor] else { return }
            let anchorEnd = clip.timelineTick(ofContentTick: anchorNote.endTick)
            let delta = controller.snapped(anchorEnd + mouseTick - startTick) - anchorEnd
            let shortest = (projectState?.snapToGrid ?? true) ? controller.gridTicks : 10
            var notes = clip.notes
            for (index, original) in originals where notes.indices.contains(index) {
                notes[index].lengthTicks = max(min(shortest, original.lengthTicks), original.lengthTicks + delta)
            }
            clip.notes = notes
        case .resizeStart(let anchor, let originals, let startTick):
            guard let anchorNote = originals[anchor] else { return }
            let anchorStart = clip.timelineTick(ofContentTick: anchorNote.startTick)
            let delta = controller.snapped(anchorStart + mouseTick - startTick) - anchorStart
            var notes = clip.notes
            for (index, original) in originals where notes.indices.contains(index) {
                let shift = min(delta, original.lengthTicks - 10)
                notes[index].startTick = max(0, original.startTick + shift)
                notes[index].lengthTicks = original.endTick - notes[index].startTick
            }
            clip.notes = notes
        case .rubberBand(let start, _, let base):
            drag = .rubberBand(start: start, current: point, base: base)
            let band = Self.frame(from: start, to: point)
            controller.selection = base.union(shownNotes(in: clip).filter { rect(ofNote: $0, in: clip).intersects(band) })
        case .velocityBand(let start, _, let base):
            drag = .velocityBand(start: start, current: point, base: base)
            let band = Self.frame(from: start, to: point)
            controller.selection = base.union(shownNotes(in: clip).filter {
                band.contains(velocityDotCenter(of: clip.notes[$0], in: clip))
            })
        case .erase:
            if let hit = note(at: point) {
                controller.deleteNotes([hit.index])
            }
        case .velocity(let lastX, let lastValue):
            let value = velocity(atY: point.y)
            setVelocities(from: (lastX, lastValue), to: (point.x, value), in: clip)
            drag = .velocity(lastX: point.x, lastValue: value)
        case .velocityNote(let index, let startY, let originals):
            guard clip.notes.indices.contains(index), let start = originals[index] else { break }
            let change = (startY - point.y) / (velocityRect.height - 4) * 127
            let value = max(1, min(127, Int(start) + Int(change.rounded())))
            // Always from the velocities at the press, so notes that reached
            // the top or bottom get their proportion back.
            let ratio = Double(value) / Double(max(1, start))
            var notes = clip.notes
            for (other, velocity) in originals where notes.indices.contains(other) {
                notes[other].velocity = UInt8(max(1, min(127, (Double(velocity) * ratio).rounded())))
            }
            if notes != clip.notes { clip.notes = notes }
        case .velocityLine(let startX, let startValue, _, let originals):
            // Notes the line no longer covers go back to their velocity.
            var notes = clip.notes
            for (index, velocity) in originals where notes.indices.contains(index) {
                notes[index].velocity = velocity
            }
            clip.notes = notes
            setVelocities(from: (startX, startValue), to: (point.x, velocity(atY: point.y)), in: clip)
            drag = .velocityLine(startX: startX, startValue: startValue, current: point, originals: originals)
        case .laneDraw(let last):
            let next = (tick: contentTick(atX: point.x, in: clip), value: laneValue(atY: point.y))
            setLaneLine(from: last, to: next, over: clip.events, in: clip)
            drag = .laneDraw(last: next)
        case .laneLine(let start, let originals):
            let end = (tick: contentTick(atX: point.x, in: clip), value: laneValue(atY: point.y))
            setLaneLine(from: start, to: end, over: originals, allowsHalfPedal: true, in: clip)
        case .laneErase(let lastX):
            eraseLaneEvents(fromX: lastX, toX: point.x, in: clip)
            drag = .laneErase(lastX: point.x)
        case .laneBand(let start, _, let base):
            drag = .laneBand(start: start, current: point, base: base)
            let band = laneBandReach(Self.frame(from: start, to: point))
            controller.selectedLanePoints = base.union(laneEvents(in: clip).filter {
                band.contains(lanePointCenter(of: $0.event, in: clip))
            }.map(\.index))
        case .lanePoints(let anchor, let targets, let events, let start, var movesTime):
            if movesTime == nil {
                let dx = abs(point.x - start.x)
                let dy = abs(point.y - start.y)
                guard max(dx, dy) >= 3 else { break }
                movesTime = dx >= dy
                drag = .lanePoints(anchor: anchor, targets: targets, events: events, start: start, movesTime: movesTime)
            }
            if movesTime == true {
                // The dragged point goes to the grid, as a dragged note does.
                let origin = clip.timelineTick(ofContentTick: events[anchor].tick)
                let moved = CGFloat(point.x - start.x) / ppt
                controller.moveLanePoints(targets, of: events, byTicks: controller.snapped(origin + Int(moved.rounded())) - origin)
            } else {
                controller.changeLanePoints(targets, of: events,
                                            byValue: laneValue(atY: point.y) - controller.lane.value(of: events[anchor]))
            }
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        switch drag {
        case .velocityNote:
            stopVelocityAudition()
            controller.endEdit()
        case .move, .resizeEnd, .resizeStart, .erase, .velocity, .velocityLine,
             .laneDraw, .laneLine, .laneErase, .lanePoints:
            controller.endEdit()
        case .keyboard(let pitch):
            controller.stopAudition(pitch: pitch)
        case .none, .rubberBand, .velocityBand, .laneBand, .ruler, .laneHeight:
            break
        }
        drag = .none
        refreshDrumLayout()
        clampScroll()
        needsDisplay = true
    }

    // MARK: Right-click menu

    /// On a note: that note (or the selection it is in) with the note
    /// commands; elsewhere the paste and select commands. Never the mixer's.
    override func menu(for event: NSEvent) -> NSMenu? {
        guard controller.clip != nil, !isLocked else { return nil }
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        // A note outside the selection becomes the selection; an empty spot
        // keeps it, so the menu can act on it.
        if let hit = note(at: point), !controller.selection.contains(hit.index) {
            controller.selection = [hit.index]
        }
        needsDisplay = true
        let controller = controller
        let hasPoints = !controller.selectedLanePoints.isEmpty
        let hasSelection = !controller.selection.isEmpty
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(ClosureMenuItem(String(localized: "Mute Notes"), symbol: "speaker.slash",
                                     enabled: controller.selectionHasUnmutedNotes, shortcut: .mute) {
            controller.setSelectionMuted(true)
        })
        menu.addItem(ClosureMenuItem(String(localized: "Unmute Notes"), symbol: "speaker.wave.2",
                                     enabled: controller.selectionHasMutedNotes, shortcut: .mute) {
            controller.setSelectionMuted(false)
        })
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(String(localized: "Cut"), symbol: "scissors", enabled: hasSelection || hasPoints,
                                     shortcut: .cut) {
            controller.cutSelection()
        })
        menu.addItem(ClosureMenuItem(String(localized: "Copy"), symbol: "doc.on.doc", enabled: hasSelection || hasPoints,
                                     shortcut: .copy) {
            controller.copySelection()
        })
        menu.addItem(ClosureMenuItem(String(localized: "Paste at Playhead"), symbol: "doc.on.clipboard",
                                     enabled: controller.canPaste, shortcut: .paste) {
            controller.paste()
        })
        menu.addItem(ClosureMenuItem(String(localized: "Duplicate Notes"), symbol: "plus.square.on.square",
                                     enabled: hasSelection, shortcut: .duplicate) {
            controller.duplicateSelection()
        })
        menu.addItem(ClosureMenuItem(hasPoints ? String(localized: "Delete Points") : String(localized: "Delete Notes"),
                                     symbol: "trash", enabled: hasSelection || hasPoints,
                                     shortcut: .delete) {
            controller.deleteSelection()
        })
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(String(localized: "Select All Notes"), symbol: nil, enabled: true,
                                     shortcut: .selectAll) {
            controller.selectAll()
        })
        return menu
    }

    override func rightMouseDown(with event: NSEvent) {
        // Shown here, not passed on: the bottom panel's SwiftUI menu (the
        // mixer's Add FX) must not open over the piano roll.
        if let menu = menu(for: event) {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        }
    }

    private func locatePlayhead(atX x: CGFloat) {
        guard let projectState, !projectState.audioEngine.isRecording else { return }
        let seconds = projectState.tempoMap.seconds(atTick: max(0, tick(atX: x)))
        projectState.audioEngine.seek(to: seconds, tracks: projectState.tracks, fxChannels: projectState.fxChannels)
        needsDisplay = true
    }

    // MARK: Velocity lane

    /// Where a note's velocity dot is drawn.
    private func velocityDotCenter(of note: MIDINote, in clip: MIDIClip) -> NSPoint {
        let lane = velocityRect
        let barX = x(ofTick: clip.timelineTick(ofContentTick: note.startTick))
        let height = CGFloat(note.velocity) / 127 * max(1, lane.height - 4)
        return NSPoint(x: barX + 1, y: lane.maxY - 2 - height)
    }

    /// The note whose velocity dot is under `point` (the nearest if several,
    /// a selected one if they lie on each other, as in a chord).
    private func velocityDot(at point: NSPoint, in clip: MIDIClip) -> Int? {
        var best: (index: Int, distance: CGFloat)?
        for index in shownNotes(in: clip) {
            let dot = velocityDotCenter(of: clip.notes[index], in: clip)
            let dx = abs(dot.x - point.x)
            let dy = abs(dot.y - point.y)
            guard dx <= Self.velocityDotGrabRadius, dy <= Self.velocityDotGrabRadius else { continue }
            let distance = dx * dx + dy * dy
            if let best, distance > best.distance { continue }
            if let best, distance == best.distance,
               controller.selection.contains(best.index) || !controller.selection.contains(index) { continue }
            best = (index, distance)
        }
        return best?.index
    }

    /// Sounds the dragged note now and every half second at its current
    /// velocity; each repeat ends the previous one, so one note sounds.
    private func startVelocityAudition(pitch: Int) {
        stopVelocityAudition()
        guard controller.auditionsNotes else { return }
        velocityAuditionPitch = pitch
        playVelocityAudition()
        let timer = Timer(timeInterval: Self.velocityAuditionInterval, repeats: true) { [weak self] _ in
            self?.playVelocityAudition()
        }
        RunLoop.main.add(timer, forMode: .common)
        velocityAuditionTimer = timer
    }

    private func playVelocityAudition() {
        guard let pitch = velocityAuditionPitch, case .velocityNote(let index, _, _) = drag,
              let clip, clip.notes.indices.contains(index) else { return }
        controller.stopAudition(pitch: pitch)
        controller.startAudition(pitch: pitch, velocity: Int(clip.notes[index].velocity))
    }

    private func stopVelocityAudition() {
        velocityAuditionTimer?.invalidate()
        velocityAuditionTimer = nil
        if let pitch = velocityAuditionPitch { controller.stopAudition(pitch: pitch) }
        velocityAuditionPitch = nil
    }

    private func velocity(atY y: CGFloat) -> Int {
        let lane = velocityRect
        return max(1, min(127, Int(((lane.maxY - 2 - y) / max(1, lane.height - 4) * 127).rounded())))
    }

    /// The notes a velocity drag acts on: the selection when there is one,
    /// else those on view.
    private func velocityTargets(in clip: MIDIClip) -> [Int] {
        controller.selection.isEmpty ? shownNotes(in: clip) : controller.validSelection(in: clip)
    }

    private func setVelocity(near x: CGFloat, to value: Int, in clip: MIDIClip) {
        var notes = clip.notes
        for index in velocityTargets(in: clip) {
            let noteX = self.x(ofTick: clip.timelineTick(ofContentTick: notes[index].startTick))
            if abs(noteX - x) <= 4 {
                notes[index].velocity = UInt8(value)
            }
        }
        clip.notes = notes
        needsDisplay = true
    }

    /// Dragging across the lane draws a line: each note passed takes the
    /// line's value at its start.
    private func setVelocities(from: (x: CGFloat, value: Int), to: (x: CGFloat, value: Int), in clip: MIDIClip) {
        let low = min(from.x, to.x) - 2
        let high = max(from.x, to.x) + 2
        var notes = clip.notes
        for index in velocityTargets(in: clip) {
            let noteX = x(ofTick: clip.timelineTick(ofContentTick: notes[index].startTick))
            guard noteX >= low, noteX <= high else { continue }
            let amount = to.x == from.x ? 1 : (noteX - from.x) / (to.x - from.x)
            let value = Double(from.value) + Double(to.value - from.value) * Double(max(0, min(1, amount)))
            notes[index].velocity = UInt8(max(1, min(127, Int(value.rounded()))))
        }
        clip.notes = notes
    }

    // MARK: Scrolling and keys

    override func scrollWheel(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 12
        // On the lane tabs it scrolls them, when they do not all fit.
        if (velocityRect.minY - Self.laneTabHeight..<velocityRect.minY).contains(point.y), controller.clip != nil {
            scrollLaneTabs(by: -(event.scrollingDeltaX + event.scrollingDeltaY) * scale)
            return
        }
        // On the ruler the wheel zooms in time, as in the track view.
        if event.modifierFlags.contains(.command) || point.y < Self.rulerHeight {
            // Zoom in time around the pointer.
            let anchor = scrollTick + Double((point.x - keyWidth) / ppt)
            controller.zoom(by: pow(1.01, Double(event.scrollingDeltaY * scale)))
            scrollTick = anchor - Double((point.x - keyWidth) / ppt)
        } else if event.modifierFlags.contains(.option) {
            let anchorPitch = Double(point.y - Self.rulerHeight + scrollY) / Double(rowHeight)
            controller.zoomRows(by: pow(1.01, Double(event.scrollingDeltaY * scale)))
            scrollY = CGFloat(anchorPitch) * rowHeight - (point.y - Self.rulerHeight)
        } else {
            if event.scrollingDeltaX != 0 {
                controller.followsArranger = false
            }
            scrollTick -= Double(event.scrollingDeltaX * scale / ppt)
            scrollY -= event.scrollingDeltaY * scale
        }
        clampScroll()
        needsDisplay = true
    }

    /// ↑↓ on a drum instrument: the next way of striking, keeping the note
    /// on screen. With Option it goes past the drum's end to the next drum.
    private func moveSelectionToVariation(step: Int, crossesDrums: Bool) {
        guard let pitch = controller.moveSelectionToVariation(step: step, crossesDrums: crossesDrums) else { return }
        let grid = gridRect
        let rowY = y(ofPitch: pitch)
        if rowY < grid.minY {
            scrollY -= grid.minY - rowY
        } else if rowY + rowHeight > grid.maxY {
            scrollY += rowY + rowHeight - grid.maxY
        }
        clampScroll()
    }

    /// ← moves the selected notes; without any it stays the rewind key
    /// (MainDAWView's key monitor asks).
    var takesArrowKeys: Bool { !isLocked && (controller.hasSelection || !controller.selectedLanePoints.isEmpty) }

    /// One bar of the meter where the selection starts.
    private func barStep(direction: Int) -> Int {
        guard let projectState, let clip else { return MusicalMeter.common.ticksPerBar }
        let first = controller.selection.filter { clip.notes.indices.contains($0) }
            .map { clip.timelineTick(ofContentTick: clip.notes[$0].startTick) }.min() ?? clip.startTick
        return projectState.tempoMap.meter(atTick: direction < 0 ? first - 1 : first).ticksPerBar
    }

    /// ← →: one grid step, with Shift a bar, with Option a fine step.
    private func moveSelection(direction: Int, modifiers: NSEvent.ModifierFlags) {
        let step: Int
        if modifiers.contains(.option) {
            step = PianoRollController.fineMoveTicks
        } else if modifiers.contains(.shift) {
            step = barStep(direction: direction)
        } else {
            step = controller.gridTicks
        }
        controller.moveSelection(byTicks: direction * step)
    }

    override func keyDown(with event: NSEvent) {
        guard !isLocked else { return }
        let octave = event.modifierFlags.contains(.shift) ? 12 : 1
        switch event.keyCode {
        case 51, 117:
            controller.deleteSelection()
        case 126 where drumLayout != nil:
            moveSelectionToVariation(step: -1, crossesDrums: event.modifierFlags.contains(.option))
        case 125 where drumLayout != nil:
            moveSelectionToVariation(step: 1, crossesDrums: event.modifierFlags.contains(.option))
        case 126:
            controller.transposeSelection(by: octave)
        case 125:
            controller.transposeSelection(by: -octave)
        case 123 where takesArrowKeys && !event.modifierFlags.contains(.command):
            moveSelection(direction: -1, modifiers: event.modifierFlags)
        case 124 where takesArrowKeys && !event.modifierFlags.contains(.command):
            moveSelection(direction: 1, modifiers: event.modifierFlags)
        case 12 where event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty:
            controller.quantize()
        default:
            super.keyDown(with: event)
            return
        }
        needsDisplay = true
    }
}
