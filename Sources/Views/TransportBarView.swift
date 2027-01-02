import SwiftUI
import AppKit
import CoreAudio

public struct TransportBarView: View {
    /// Only for the play button's Space shortcut (see ChatInputFocus).
    @ObservedObject private var chatFocus = ChatCenter.shared.focus
    /// Zoom and track height: observed so this view follows them (see
    /// `ProjectState.timelineGeometry`).
    @EnvironmentObject var timelineGeometry: TimelineGeometry
    @ObservedObject public var audioEngine: AudioEngineManager
    @ObservedObject public var projectState: ProjectState
    /// Whether the AI lamp takes room in the bar.
    @ObservedObject private var controlCenter = ControlCenter.shared
    @State private var showingBufferSettings = false
    @State private var isShowingClickVolume = false
    @State private var bpmText = "120"
    @FocusState private var focusedField: FocusedField?

    private enum FocusedField {
        case bpm
    }

    public init(audioEngine: AudioEngineManager, projectState: ProjectState) {
        self.audioEngine = audioEngine
        self.projectState = projectState
    }

    private var isTransportActive: Bool {
        audioEngine.isPlaying || audioEngine.isStartingPlayback
    }

    private var rollbackHelp: LocalizedStringKey {
        let bars = projectState.recordRollbackBars
        if projectState.recordRollbackEnabled {
            return "Disable Rollback Recording (\(bars) bars)"
        }
        return "Enable Rollback Recording (\(bars) bars)"
    }

    /// The tuner window; opening it listens to the selected track's input
    /// when that track is armed, otherwise to the last chosen input.
    private var tunerVisibility: Binding<Bool> {
        Binding(
            get: { audioEngine.isTunerVisible },
            set: { isVisible in
                if isVisible,
                   let track = projectState.tracks.first(where: { $0.id == projectState.selectedTrackId }),
                   track.isAudioRecordArmed {
                    audioEngine.tunerHost.select(channel: track.inputChannelIndex)
                }
                audioEngine.isTunerVisible = isVisible
            }
        )
    }

    private func commitBPMText() {
        // Untouched: the text may be rounded, the tempo is not.
        guard bpmText != shownBPMText() else { return }
        if let value = Double(bpmText.trimmingCharacters(in: .whitespacesAndNewlines)) {
            projectState.setTempoAtPlayhead(TempoMap.clampedBPM(value))
        }
        bpmText = shownBPMText()
    }

    /// The tempo at the playhead.
    private func shownBPMText(at time: Double? = nil) -> String {
        let bpm = audioEngine.tempoMap.bpm(atSeconds: time ?? audioEngine.currentTime)
        return bpm == bpm.rounded() ? String(format: "%.0f", bpm) : String(format: "%.1f", bpm)
    }

    public var body: some View {
        // The width decides what the bar shows (TransportBarLayout).
        GeometryReader { geometry in
            bar(TransportBarLayout(
                width: geometry.size.width,
                showsBeats: projectState.showsBeats,
                hasLamp: controlCenter.isEnabled
            ))
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .leading)
        }
        .frame(height: TransportBarLayout.height)
        .clipped()
        .background(Color(red: 0.16, green: 0.17, blue: 0.20))
        .overlay(
            Rectangle()
                .stroke(Color.white.opacity(0.08), lineWidth: 0.5)
        )
        .zIndex(2)
        .sheet(isPresented: $showingBufferSettings) {
            BufferSettingsView(
                deviceManager: projectState.deviceManager,
                audioEngine: audioEngine,
                projectState: projectState,
                onAudioDevicesChanged: {
                    // Let the sheet close before the modal alert appears.
                    DispatchQueue.main.async {
                        projectState.promptRestartForAudioSettings()
                    }
                }
            )
        }
    }

    private func bar(_ layout: TransportBarLayout) -> some View {
        HStack(spacing: layout.gap) {
            transportButtons
            display(layout)
            viewControls(layout)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.leading, TransportBarLayout.margin)
        .padding(.trailing, layout.trailingMargin)
    }

    private var transportButtons: some View {
        // Transport Controls: Rewind, Stop, Play, Record
        HStack(spacing: 4) {
            Button(action: { showingBufferSettings = true }) {
                Image(systemName: "gearshape")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.white.opacity(0.75))
                    .frame(width: 34, height: 28)
                    .background(Color.white.opacity(0.08))
                    .cornerRadius(5)
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(audioEngine.isPlaying || audioEngine.isRecording)
            .help("Settings")

            Button(action: { projectState.undo() }) {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(projectState.canUndo ? .white : .white.opacity(0.3))
                    .frame(width: 34, height: 28)
                    .background(Color.white.opacity(0.08))
                    .cornerRadius(5)
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(!projectState.canUndo || audioEngine.isPlaying || audioEngine.isRecording)
            .help("Undo Clip Edit")

            Button(action: { projectState.redo() }) {
                Image(systemName: "arrow.uturn.forward")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(projectState.canRedo ? .white : .white.opacity(0.3))
                    .frame(width: 34, height: 28)
                    .background(Color.white.opacity(0.08))
                    .cornerRadius(5)
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(!projectState.canRedo || audioEngine.isPlaying || audioEngine.isRecording)
            .help("Redo Clip Edit")

            // Rewind (|<<)
            Button(action: {
                projectState.rewindToSongStart()
            }) {
                Image(systemName: "backward.end.fill")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 34, height: 28)
                    .background(Color.white.opacity(0.12))
                    .cornerRadius(5)
            }
            .buttonStyle(PlainButtonStyle())
            .help("Rewind to Song Start (on or before it: to 00:00.000)")

            // Shares the punch's range; one turns the other off.
            Button {
                projectState.setRepeatEnabled(!projectState.punchRange.repeats)
            } label: {
                let isOn = projectState.punchRange.repeats
                // Recordings do not repeat: still on, but grey.
                let onColor = audioEngine.isRecordPass ? Color.gray : .green
                Image(systemName: "repeat")
                    .font(.system(size: 11, weight: .black))
                    .foregroundColor(isOn ? .black : .green.opacity(0.75))
                    .frame(width: 34, height: 20)
                    .background(isOn ? onColor : Color.white.opacity(0.08))
                    .cornerRadius(3)
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(audioEngine.isRecordPass)
            .help(projectState.punchRange.repeats ? "Disable Repeat" : "Repeat the Range on Playback")

            Button(action: {
                DispatchQueue.main.async {
                    projectState.toggleTransport(recordArmedTracks: false)
                }
            }) {
                Image(systemName: isTransportActive ? "pause.fill" : "play.fill")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(isTransportActive ? .black : .green)
                    .frame(width: 40, height: 28)
                    .background(
                        isTransportActive
                            ? Color.green
                            : Color.green.opacity(0.18)
                    )
                    .cornerRadius(5)
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(Color.green.opacity(0.6), lineWidth: 1)
                    )
            }
            .buttonStyle(PlainButtonStyle())
            // Not while the chat's input has the keyboard: Space types there.
            .keyboardShortcut(chatFocus.isFocused ? nil : KeyboardShortcut(.space, modifiers: []))
            .help("Start / Pause (Spacebar)")

            // Record status indicator / start recording
            let anyArmed = projectState.tracks.contains { $0.isRecordArmed }
            Button(action: {
                DispatchQueue.main.async {
                    projectState.toggleTransport(recordArmedTracks: true)
                }
            }) {
                Circle()
                    .fill(audioEngine.isRecording ? Color.red : (anyArmed ? Color.red.opacity(0.8) : Color.white.opacity(0.12)))
                    .frame(width: 14, height: 14)
                    .frame(width: 34, height: 28)
                    .background(Color.white.opacity(0.08))
                    .cornerRadius(5)
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(audioEngine.isRecording ? Color.red : Color.clear, lineWidth: 1.5)
                    )
            }
            .buttonStyle(PlainButtonStyle())
            .help(anyArmed ? "Record Armed Tracks (R)" : "No Tracks Armed for Recording")

            // Fixed from the Record button until stop; an enabled punch
            // blinks meanwhile while standing by and is lit while
            // recording inside the range (like the punch range).
            Button {
                projectState.setPunchEnabled(!projectState.punchRange.enabled)
            } label: {
                let isOn = projectState.punchRange.enabled
                Blinking(isActive: isOn && audioEngine.isRecordPass && !audioEngine.isPunchRecording) { isLit in
                    Text("P")
                        .font(.system(size: 11, weight: .black))
                        .foregroundColor(isOn ? .black : .red.opacity(0.75))
                        .frame(width: 34, height: 20)
                        .background(isOn ? Color.red.opacity(isLit ? 1.0 : 0.35) : Color.white.opacity(0.08))
                        .cornerRadius(3)
                }
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(audioEngine.isRecordPass)
            .help(projectState.punchRange.enabled ? "Disable Punch In/Out" : "Enable Punch In/Out")

            // Rollback recording; a punch recording ignores it (dimmed).
            Button {
                projectState.recordRollbackEnabled.toggle()
            } label: {
                let isOn = projectState.recordRollbackEnabled
                HStack(spacing: 1) {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 9, weight: .black))
                    Text(verbatim: "\(projectState.recordRollbackBars)")
                        .font(.system(size: 11, weight: .black))
                }
                .foregroundColor(isOn ? .black : .red.opacity(0.75))
                .frame(width: 34, height: 20)
                .background(isOn ? Color.red : Color.white.opacity(0.08))
                .cornerRadius(3)
                .opacity(isOn && projectState.punchRange.enabled ? 0.45 : 1.0)
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(audioEngine.isPlaying || audioEngine.isRecording)
            .help(rollbackHelp)

            // MIDI recording: overdub (keep the notes already there) or
            // replace (remove them in the recorded range).
            Button {
                projectState.midiRecordMode = projectState.midiRecordMode == .overdub ? .replace : .overdub
            } label: {
                let isReplace = projectState.midiRecordMode == .replace
                HStack(spacing: 1) {
                    Image(systemName: "pianokeys")
                        .font(.system(size: 8, weight: .bold))
                    Image(systemName: isReplace ? "arrow.left.arrow.right" : "plus")
                        .font(.system(size: 8, weight: .black))
                }
                .foregroundColor(isReplace ? .black : .red.opacity(0.75))
                .frame(width: 34, height: 20)
                .background(isReplace ? Color.red : Color.white.opacity(0.08))
                .cornerRadius(3)
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(audioEngine.isRecording)
            .help(projectState.midiRecordMode == .replace
                ? "MIDI Recording: Replace (notes in the recorded range are removed)"
                : "MIDI Recording: Overdub (notes already there are kept)")

            Toggle(isOn: $audioEngine.metronomeEnabled) {
                Image(systemName: "metronome")
                    .font(.system(size: 13, weight: .bold))
            }
            .toggleStyle(.button)
            .tint(audioEngine.metronomeEnabled ? .orange : .white.opacity(0.35))
            .frame(width: 34, height: 28)
            .help("Toggle Metronome Click (right-click for click volume)")
            // Right-click: a fader for the click volume, usable while
            // playing.
            .background(RightClickCatcher { isShowingClickVolume = true })
            .popover(isPresented: $isShowingClickVolume, arrowEdge: .bottom) {
                ClickVolumeFader(audioEngine: audioEngine)
            }

            Toggle(isOn: tunerVisibility) {
                Image(systemName: "tuningfork")
                    .font(.system(size: 13, weight: .bold))
            }
            .toggleStyle(.button)
            .tint(audioEngine.isTunerVisible ? .cyan : .white.opacity(0.35))
            .frame(width: 34, height: 28)
            .help("Show/Hide Tuner")

            Button(action: { projectState.saveProjectAndShowConfirmation() }) {
                Image(systemName: "square.and.arrow.down")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.cyan.opacity(audioEngine.isPlaying ? 0.35 : 0.9))
                    .frame(width: 34, height: 28)
                    .background(Color.white.opacity(0.08))
                    .cornerRadius(5)
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(audioEngine.isPlaying || audioEngine.isRecording)
            .help("Save Project")

            Button(action: { projectState.loadProject() }) {
                Image(systemName: "folder")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.cyan.opacity(audioEngine.isPlaying ? 0.35 : 0.9))
                    .frame(width: 34, height: 28)
                    .background(Color.white.opacity(0.08))
                    .cornerRadius(5)
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(audioEngine.isPlaying || audioEngine.isRecording)
            .help("Open Project")

            Button(action: { projectState.snapToGrid.toggle() }) {
                Image(systemName: projectState.snapToGrid ? "square.grid.3x3.fill" : "square.grid.3x3")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(projectState.snapToGrid ? .black : .white.opacity(0.75))
                    .frame(width: 34, height: 28)
                    .background(projectState.snapToGrid ? Color.orange : Color.white.opacity(0.08))
                    .cornerRadius(5)
                    .modifier(SnapBlink(isSnapping: projectState.snapToGrid))
            }
            .buttonStyle(PlainButtonStyle())
            .help(projectState.snapToGrid ? "Disable Beat Snap" : "Enable Beat Snap")

            Button(action: { projectState.autoScrollEnabled.toggle() }) {
                // |-> : the view follows the playhead.
                HStack(spacing: 1) {
                    Rectangle()
                        .frame(width: 2, height: 12)
                    Image(systemName: "arrow.right")
                        .font(.system(size: 12, weight: .bold))
                }
                .foregroundColor(projectState.autoScrollEnabled ? .black : .white.opacity(0.75))
                .frame(width: 34, height: 28)
                .background(projectState.autoScrollEnabled ? Color.orange : Color.white.opacity(0.08))
                .cornerRadius(5)
            }
            .buttonStyle(PlainButtonStyle())
            .help(projectState.autoScrollEnabled ? "Disable Auto-Scroll" : "Enable Auto-Scroll")
        }
    }

    /// LCD Display: Time & Audio Format (dark glass style)
    private func display(_ layout: TransportBarLayout) -> some View {
        HStack(spacing: 16) {
            // Time counter; a click switches between beats and time.
            Button(action: {
                projectState.showsBeats.toggle()
            }) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("TIME")
                        .font(.system(size: 8, weight: .black))
                        .foregroundColor(.white.opacity(0.4))
                    TransportTimeText(
                        clock: audioEngine.transportClock,
                        showsBeats: projectState.showsBeats,
                        tempoMap: audioEngine.tempoMap
                    )
                        .font(.system(size: 17, weight: .bold, design: .monospaced))
                        .foregroundColor(audioEngine.isRecording ? Color.red : Color.cyan)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PlainButtonStyle())
            .help("Switch Between Beats and Time")

            if layout.shows(.tempo) {
                Divider()
                    .frame(height: 24)
                    .background(Color.white.opacity(0.15))

                VStack(alignment: .leading, spacing: 2) {
                    Text("TEMPO")
                        .font(.system(size: 8, weight: .black))
                        .foregroundColor(.white.opacity(0.4))
                    HStack(spacing: 3) {
                        TextField("BPM", text: $bpmText)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .frame(width: 38)
                            .multilineTextAlignment(.trailing)
                            .focused($focusedField, equals: .bpm)
                            .onAppear {
                                bpmText = shownBPMText()
                            }
                            .onChange(of: audioEngine.tempoMap.tempos) { _ in
                                if focusedField != .bpm { bpmText = shownBPMText() }
                            }
                            // Follows the playhead where the tempo changes.
                            .onReceive(audioEngine.transportClock.$time.map { shownBPMText(at: $0) }.removeDuplicates()) { text in
                                if focusedField != .bpm, bpmText != text { bpmText = text }
                            }
                            .onChange(of: bpmText) { newValue in
                                let sanitizedValue = newValue.filter { !$0.isWhitespace }
                                if sanitizedValue != newValue {
                                    bpmText = sanitizedValue
                                    return
                                }
                                // A song with one tempo and nothing to move follows the typing.
                                guard focusedField == .bpm, audioEngine.tempoMap.hasOneTempo, !projectState.hasTimedContent,
                                      let value = Double(newValue),
                                      value >= 20.0,
                                      value <= 400.0 else { return }
                                audioEngine.commitBPM(value)
                            }
                            .onSubmit {
                                commitBPMText()
                            }
                            .onChange(of: focusedField) { newValue in
                                if newValue == nil {
                                    commitBPMText()
                                }
                            }
                        Text("BPM")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(.orange)
                    }
                }

            }

            if layout.shows(.meter) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("METER")
                        .font(.system(size: 8, weight: .black))
                        .foregroundColor(.white.opacity(0.4))
                    TimeSignaturePicker(audioEngine: audioEngine, projectState: projectState)
                }
            }

            // Format & Sample Rate Badge
            if layout.shows(.format) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("FORMAT")
                        .font(.system(size: 8, weight: .black))
                        .foregroundColor(.white.opacity(0.4))
                    HStack(spacing: 6) {
                        Text("24-bit WAV")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundColor(.orange)

                        Text(verbatim: ExportSettings.sampleRateLabel(audioEngine.hardwareSampleRate))
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.white.opacity(0.15))
                            .cornerRadius(3)
                    }
                }
            }
        }
        .frame(height: 38, alignment: .leading)
        .layoutPriority(1)
        .fixedSize(horizontal: true, vertical: true)
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .background(Color(red: 0.10, green: 0.11, blue: 0.13))
        .cornerRadius(6)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.white.opacity(0.12), lineWidth: 0.5)
        )
    }

    /// Zoom, track height, waveform scale, the AI lamp, the ruler switch and
    /// the chat, at the right end.
    private func viewControls(_ layout: TransportBarLayout) -> some View {
        HStack(spacing: TransportBarLayout.spacing) {
            // Zoom Controls
            if layout.shows(.zoomButtons) {
                HStack(spacing: 2) {
                    Button(action: { projectState.zoomOut() }) {
                        Image(systemName: "minus.magnifyingglass")
                            .font(.system(size: 11))
                            .foregroundColor(.white.opacity(0.7))
                            .frame(width: 24, height: 24)
                            .background(Color.white.opacity(0.08))
                            .cornerRadius(4)
                    }
                    .buttonStyle(PlainButtonStyle())

                    Button(action: { projectState.zoomIn() }) {
                        Image(systemName: "plus.magnifyingglass")
                            .font(.system(size: 11))
                            .foregroundColor(.white.opacity(0.7))
                            .frame(width: 24, height: 24)
                            .background(Color.white.opacity(0.08))
                            .cornerRadius(4)
                    }
                    .buttonStyle(PlainButtonStyle())
                }
            }

            if layout.shows(.zoomSlider) {
                HStack(spacing: 5) {
                    Image(systemName: "timeline.selection")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: TransportBarLayout.iconWidth)
                        .foregroundColor(.white.opacity(0.6))
                    // Logarithmic, so each step zooms by the same ratio.
                    Slider(
                        value: Binding(
                            get: { log2(Double(projectState.pixelsPerSecond)) },
                            set: { projectState.setPixelsPerSecond(CGFloat(pow(2.0, $0))) }
                        ),
                        in: log2(Double(ProjectState.minimumPixelsPerSecond))...log2(Double(ProjectState.maximumPixelsPerSecond))
                    )
                    .frame(width: layout.zoomLength)
                    .accentColor(.cyan)
                    Text("\(Int(projectState.pixelsPerSecond))")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.7))
                        .frame(width: 28, alignment: .trailing)
                        .help("Timeline pixels per second")
                }
            }

            if layout.shows(.heightSlider) {
                HStack(spacing: 4) {
                    Image(systemName: "rectangle.split.3x1")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: TransportBarLayout.iconWidth)
                        .foregroundColor(.white.opacity(0.6))
                    Slider(
                        value: Binding(
                            get: { projectState.trackHeightScale },
                            set: { projectState.zoomTrackHeightAroundCurrentTrack($0) }
                        ),
                        in: ProjectState.minimumTrackHeightScale...ProjectState.maximumTrackHeightScale
                    )
                        .frame(width: layout.otherLength)
                        .accentColor(.yellow)
                        // Double-click: back to the smallest height that still
                        // shows the track buttons.
                        .background(DoubleClickMonitor {
                            projectState.zoomTrackHeightAroundCurrentTrack(ProjectState.controlsTrackHeightScale)
                        })
                        .help("Double-click: smallest height with buttons")
                    Text("×\(String(format: "%.1f", projectState.trackHeightScale))")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.7))
                        .frame(width: 28, alignment: .trailing)
                        .help("All track heights")

                    if layout.shows(.waveformSlider) {
                        Image(systemName: "waveform.path.ecg")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: TransportBarLayout.iconWidth)
                            .foregroundColor(.white.opacity(0.6))
                        Slider(
                            value: Binding(
                                get: { log2(Double(projectState.waveformScalePreview.target ?? projectState.waveformVerticalScale)) },
                                set: { projectState.previewWaveformVerticalScale(CGFloat(pow(2.0, $0))) }
                            ),
                            in: 0.0...log2(Double(ProjectState.maximumWaveformVerticalScale))
                        )
                        .frame(width: layout.otherLength)
                        .accentColor(.orange)
                        PreviewValueText(preview: projectState.waveformScalePreview, value: projectState.waveformVerticalScale) {
                            "×\(String(format: $0 < 10.0 ? "%.1f" : "%.0f", $0))"
                        }
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundColor(.white.opacity(0.7))
                            .frame(width: 30, alignment: .trailing)
                            .help("Waveform vertical scale")
                    }
                }
            }

            if layout.shows(.lamp) {
                ControlLampView(controlCenter: controlCenter, activity: controlCenter.activity)
            }

            ChatButtonView(chat: ChatCenter.shared)
        }
    }
}

/// What the bar shows at a width. In a narrow window the sliders get shorter,
/// then the parts go away one by one (in the order of `Part`), so that the chat
/// button at the right end always stays. The Windows version has the same rules.
struct TransportBarLayout {
    /// In the order they are hidden.
    enum Part: Int, CaseIterable {
        case waveformSlider, heightSlider, zoomSlider, format, meter, zoomButtons, lamp, tempo
    }

    static let height: CGFloat = 62
    static let margin: CGFloat = 14
    static let spacing: CGFloat = 12
    static let iconWidth: CGFloat = 14
    private static let fullZoomLength: CGFloat = 90
    private static let fullOtherLength: CGFloat = 70
    private static let shortestLength: CGFloat = 40
    /// 15 buttons of 34 and the play button of 40, 4 apart.
    private static let buttonsWidth: CGFloat = 15 * 34 + 40 + 15 * 4
    private static let timeWidth = textWidth("00:00:00.000", size: 17, weight: .bold)
    private static let beatsWidth = textWidth("0000:00", size: 17, weight: .bold)
    private static let formatWidth = textWidth("24-bit WAV", size: 11, weight: .semibold) + 6
        + NSAttributedString(string: "176.4 kHz", attributes: [.font: NSFont.systemFont(ofSize: 10, weight: .bold)]).size().width + 8
    private static let tempoWidth: CGFloat = 38 + 3 + 25
    /// Two values of two digits, and the slash.
    private static let meterWidth: CGFloat = 50

    private let visible: Set<Part>
    let zoomLength: CGFloat
    let otherLength: CGFloat
    /// Between the buttons, the display and the right side.
    let gap: CGFloat
    let trailingMargin: CGFloat

    func shows(_ part: Part) -> Bool { visible.contains(part) }

    init(width: CGFloat, showsBeats: Bool, hasLamp: Bool) {
        var visible = Set(Part.allCases)
        if !hasLamp { visible.remove(.lamp) }

        // Room left over beside the shortest sliders.
        func spare(_ visible: Set<Part>) -> CGFloat {
            func part(_ part: Part, _ width: CGFloat) -> CGFloat { visible.contains(part) ? width : 0 }
            let display = 28 + (showsBeats ? Self.beatsWidth : Self.timeWidth)
                + part(.tempo, 16 + 1 + 16 + Self.tempoWidth)
                + part(.meter, 16 + Self.meterWidth)
                + part(.format, 16 + Self.formatWidth)
            let right = part(.zoomButtons, 24 + 2 + 24 + Self.spacing)
                + part(.zoomSlider, Self.iconWidth + 5 + Self.shortestLength + 5 + 28 + Self.spacing)
                + part(.heightSlider, Self.iconWidth + 4 + Self.shortestLength + 4 + 28 + Self.spacing)
                + part(.waveformSlider, 4 + Self.iconWidth + 4 + Self.shortestLength + 4 + 30)
                + part(.lamp, 28 + Self.spacing)
                + 34
            return width - 2 * Self.margin - 2 * Self.spacing - Self.buttonsWidth - display - right
        }

        for part in Part.allCases where spare(visible) < 0 {
            visible.remove(part)
        }
        self.visible = visible

        // The room is shared in proportion to the sliders' full lengths.
        let room = spare(visible)
        let otherCount = CGFloat((visible.contains(.heightSlider) ? 1 : 0) + (visible.contains(.waveformSlider) ? 1 : 0))
        let stretch = (visible.contains(.zoomSlider) ? Self.fullZoomLength - Self.shortestLength : 0)
            + otherCount * (Self.fullOtherLength - Self.shortestLength)
        let share = stretch > 0 ? min(1, max(0, room / stretch)) : 0
        zoomLength = (Self.shortestLength + share * (Self.fullZoomLength - Self.shortestLength)).rounded(.down)
        otherLength = (Self.shortestLength + share * (Self.fullOtherLength - Self.shortestLength)).rounded(.down)

        // At the smallest window width the chat button takes some of the
        // space around the display and at the right end.
        let missing = max(0, -room)
        gap = max(4, Self.spacing - missing / 3)
        trailingMargin = max(4, Self.margin - missing / 3)
    }

    private static func textWidth(_ text: String, size: CGFloat, weight: NSFont.Weight) -> CGFloat {
        let font = NSFont.monospacedSystemFont(ofSize: size, weight: weight)
        return NSAttributedString(string: text, attributes: [.font: font]).size().width.rounded(.up)
    }
}

/// A control's value label that follows its preview while the control moves.
private struct PreviewValueText: View {
    @ObservedObject var preview: PreviewScale
    let value: CGFloat
    let format: (CGFloat) -> String

    var body: some View {
        Text(verbatim: format(preview.target ?? value))
    }
}

/// The click volume as a vertical fader, popped up from the metronome
/// button. It changes the volume at once, also while playing.
private struct ClickVolumeFader: View {
    @ObservedObject var audioEngine: AudioEngineManager

    var body: some View {
        VStack(spacing: 6) {
            Text("Click")
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(.secondary)
            // Drawn here rather than a rotated Slider: a rotated AppKit
            // slider takes clicks but is not drawn in a popover.
            VerticalLevelFader(value: $audioEngine.metronomeVolume)
                .frame(width: 28, height: 140)
            Text(verbatim: "\(Int((audioEngine.metronomeVolume * 100.0).rounded()))%")
                .font(.system(size: 10, weight: .semibold))
                .monospacedDigit()
        }
        .padding(10)
    }
}

/// A vertical fader for a 0...1 value: click or drag anywhere on it.
private struct VerticalLevelFader: View {
    @Binding var value: Double

    var body: some View {
        GeometryReader { geometry in
            let height = geometry.size.height
            let knobHeight: CGFloat = 10
            let travel = max(1, height - knobHeight)
            let level = CGFloat(min(1, max(0, value)))
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.secondary.opacity(0.3))
                    .frame(width: 4)
                    .frame(maxHeight: .infinity)
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.orange)
                    .frame(width: 4, height: knobHeight / 2 + travel * level)
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.white)
                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.black.opacity(0.35), lineWidth: 0.5))
                    .frame(width: 24, height: knobHeight)
                    .offset(y: -travel * level)
            }
            .frame(width: geometry.size.width, height: height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        let fromBottom = height - knobHeight / 2 - drag.location.y
                        value = Double(min(1, max(0, fromBottom / travel)))
                    }
            )
        }
    }
}

/// Calls `action` on a right-click (or Control-click) on the view it is the
/// background of, leaving left-clicks to the view.
private struct RightClickCatcher: NSViewRepresentable {
    let action: @MainActor () -> Void

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.action = action
        return view
    }

    func updateNSView(_ nsView: CatcherView, context: Context) {
        nsView.action = action
    }

    final class CatcherView: NSView {
        var action: (@MainActor () -> Void)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                removeMonitor()
            } else if monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
                    self?.handle(event) ?? event
                }
            }
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            guard let window, event.window === window, window.attachedSheet == nil, !ClipStretcher.isRunning else { return event }
            if event.type == .leftMouseDown && !event.modifierFlags.contains(.control) { return event }
            let point = convert(event.locationInWindow, from: nil)
            guard visibleRect.contains(point) else { return event }
            action?()
            return nil
        }

        private func removeMonitor() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        deinit {
            removeMonitor()
        }
    }
}

/// The time counter, observing only the playhead.
private struct TransportTimeText: View {
    @ObservedObject var clock: TransportClock
    let showsBeats: Bool
    let tempoMap: TempoMap

    var body: some View {
        Text(showsBeats ? barBeatString : timeString)
    }

    private var timeString: String {
        let totalSeconds = clock.time
        let minutes = Int(totalSeconds) / 60
        let seconds = Int(totalSeconds) % 60
        let milliseconds = Int((totalSeconds.truncatingRemainder(dividingBy: 1.0)) * 1000)
        return String(format: "%02d:%02d:%02d.%03d", minutes / 60, minutes % 60, seconds, milliseconds)
    }

    private var barBeatString: String {
        // The nearest tick, so a playhead on a beat never shows the one before.
        let position = tempoMap.position(ofTick: tempoMap.tick(atSeconds: clock.time))
        return String(format: "%03d:%02d", position.bar + 1, position.beat + 1)
    }
}

/// The project's time signature: beats per bar / note value of a beat.
private struct TimeSignaturePicker: View {
    @ObservedObject var audioEngine: AudioEngineManager
    let projectState: ProjectState
    /// Bar of the time signature the playhead is in.
    @State private var section = 0

    private func change(at time: Double) -> MeterChange {
        let map = audioEngine.tempoMap
        return map.meterChange(atTick: map.tick(atSeconds: time))
    }

    private var meter: MusicalMeter {
        let meters = audioEngine.tempoMap.meters
        return (meters.last { $0.bar <= section } ?? meters[0]).meter
    }

    var body: some View {
        HStack(spacing: 1) {
            part(meter.beatsPerBar, choices: MusicalMeter.selectableBeatsPerBar) { value in
                projectState.setMeterAtPlayhead(MusicalMeter(beatsPerBar: value, beatUnit: meter.beatUnit))
            }
            Text(verbatim: "/")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundColor(.white.opacity(0.5))
            part(meter.beatUnit, choices: MusicalMeter.selectableBeatUnits) { value in
                projectState.setMeterAtPlayhead(MusicalMeter(beatsPerBar: meter.beatsPerBar, beatUnit: value))
            }
        }
        .onReceive(audioEngine.transportClock.$time.map { change(at: $0).bar }.removeDuplicates()) { section = $0 }
        .onChange(of: audioEngine.tempoMap.meters) { _ in section = change(at: audioEngine.currentTime).bar }
    }

    private func part(_ value: Int, choices: [Int], select: @escaping (Int) -> Void) -> some View {
        Menu {
            ForEach(choices, id: \.self) { choice in
                Button(String(choice)) { select(choice) }
            }
        } label: {
            Text(verbatim: String(value))
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundColor(.orange)
                .padding(.horizontal, 3)
                .background(Color.white.opacity(0.08))
                .cornerRadius(3)
        }
        .menuStyle(BorderlessButtonMenuStyle())
        .menuIndicator(.hidden)
        .fixedSize()
    }
}

private struct BufferSettingsView: View {
    @ObservedObject var deviceManager: AudioDeviceManager
    @ObservedObject var audioEngine: AudioEngineManager
    @ObservedObject var projectState: ProjectState
    /// Called after a change that needs a restart (device, sample rate or
    /// language) was applied.
    let onAudioDevicesChanged: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selectedBufferSize: Int
    @State private var selectedInputDeviceID: AudioDeviceID
    @State private var selectedOutputDeviceID: AudioDeviceID
    @State private var selectedSampleRate: Double
    @State private var recordingCompensationText: String
    @State private var clickTimingOffsetText: String
    @State private var rollbackBarsText: String
    @State private var autosaveIntervalText = "\(AutosaveSettings.intervalMinutes)"
    @State private var autosaveFileCountText = "\(AutosaveSettings.fileCount)"
    @State private var selectedLanguage = AppLanguage.current
    @State private var externalControlEnabled = ControlCenter.shared.isEnabled
    @State private var usesARA = ARAClipHost.isOn
    @State private var chatAutoAllowsMyDAW = ChatCenter.autoAllowsMyDAW
    @State private var chatAutoAllowsAll = ChatCenter.autoAllowsAll
    @State private var didCopyRegistrationCommand = false
    @ObservedObject private var controlCenter = ControlCenter.shared

    private let bufferSizes = [128, 256, 512, 1024, 2048, 4096]
    private let sampleRates = [44100.0, 48000.0, 88200.0, 96000.0]

    init(
        deviceManager: AudioDeviceManager,
        audioEngine: AudioEngineManager,
        projectState: ProjectState,
        onAudioDevicesChanged: @escaping () -> Void
    ) {
        self.deviceManager = deviceManager
        self.audioEngine = audioEngine
        self.projectState = projectState
        _rollbackBarsText = State(initialValue: "\(projectState.recordRollbackBars)")
        self.onAudioDevicesChanged = onAudioDevicesChanged
        _selectedBufferSize = State(initialValue: deviceManager.bufferFrameSize)
        _selectedInputDeviceID = State(initialValue: deviceManager.selectedInputDeviceID)
        _selectedOutputDeviceID = State(initialValue: deviceManager.selectedOutputDeviceID)
        _selectedSampleRate = State(initialValue: audioEngine.deviceSampleRate)
        _recordingCompensationText = State(
            initialValue: String(format: "%.1f", audioEngine.manualRecordingCompensationMs)
        )
        _clickTimingOffsetText = State(
            initialValue: String(format: "%.1f", audioEngine.metronomeTimingOffsetMs)
        )
    }

    private func commitRecordingCompensation() {
        guard let value = Double(recordingCompensationText) else {
            recordingCompensationText = String(format: "%.1f", audioEngine.manualRecordingCompensationMs)
            return
        }
        audioEngine.manualRecordingCompensationMs = value
        recordingCompensationText = String(format: "%.1f", audioEngine.manualRecordingCompensationMs)
    }

    private func commitClickTimingOffset() {
        guard let value = Double(clickTimingOffsetText) else {
            clickTimingOffsetText = String(format: "%.1f", audioEngine.metronomeTimingOffsetMs)
            return
        }
        audioEngine.metronomeTimingOffsetMs = value
        clickTimingOffsetText = String(format: "%.1f", audioEngine.metronomeTimingOffsetMs)
    }

    private func commitRollbackBars() {
        let range = ProjectState.recordRollbackBarsRange
        if let value = Int(rollbackBarsText.trimmingCharacters(in: .whitespaces)) {
            projectState.recordRollbackBars = min(range.upperBound, max(range.lowerBound, value))
        }
        rollbackBarsText = "\(projectState.recordRollbackBars)"
    }

    /// Out-of-range numbers go to the nearest limit; other text is ignored.
    private func commitAutosaveSettings() {
        if let value = Int(autosaveIntervalText.trimmingCharacters(in: .whitespaces)) {
            AutosaveSettings.intervalMinutes = value
        }
        if let value = Int(autosaveFileCountText.trimmingCharacters(in: .whitespaces)) {
            AutosaveSettings.fileCount = value
        }
    }

    private func sectionHeader(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.subheadline.weight(.bold))
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.caption)
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Settings")
                .font(.headline)

            // Side by side, so the sheet fits the screen of a small Mac.
            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 8) {
                        sectionHeader("Environment")
                        Picker("Language", selection: $selectedLanguage) {
                            ForEach(AppLanguage.allCases) { language in
                                Text(verbatim: language.displayName).tag(language)
                            }
                        }
                        .pickerStyle(.menu)
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 8) {
                        sectionHeader("Audio")
                        HStack(spacing: 8) {
                            Text("Recordings folder")
                            Text(audioEngine.recordingsDirectory.path)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        Picker("Input device", selection: $selectedInputDeviceID) {
                            ForEach(deviceManager.inputDevices) { device in
                                Text(device.name).tag(device.id)
                            }
                        }
                        .pickerStyle(.menu)

                        Picker("Output device", selection: $selectedOutputDeviceID) {
                            ForEach(deviceManager.outputDevices) { device in
                                Text(device.name).tag(device.id)
                            }
                        }
                        .pickerStyle(.menu)

                        Picker("Sample rate", selection: $selectedSampleRate) {
                            ForEach(sampleRates, id: \.self) { rate in
                                Text(verbatim: ExportSettings.sampleRateLabel(rate)).tag(rate)
                            }
                        }
                        .pickerStyle(.menu)

                        Picker("Buffer size", selection: $selectedBufferSize) {
                            ForEach(bufferSizes, id: \.self) { size in
                                Text("\(size) frames (\(String(format: "%.1f", Double(size) / max(1.0, audioEngine.hardwareSampleRate) * 1000.0)) ms)")
                                    .tag(size)
                            }
                        }
                        .pickerStyle(.menu)
                        note("Input and output devices use the same Core Audio buffer size.")
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 8) {
                        sectionHeader("Compensation")
                        HStack {
                            Text("Recording latency (optional)")
                            TextField("0", text: $recordingCompensationText)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 72)
                                .onSubmit {
                                    commitRecordingCompensation()
                                }
                            Text("ms")
                        }
                        note("Corrects the position of recorded clips. Positive values move them earlier.")

                        HStack {
                            Text("Click timing")
                            TextField("0", text: $clickTimingOffsetText)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 72)
                                .onSubmit {
                                    commitClickTimingOffset()
                                }
                            Text("ms")
                        }
                        note("Corrects when the click sounds. Positive values make it sound later.")
                    }
                }
                .frame(width: 400, alignment: .topLeading)

                Divider()

                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 8) {
                        sectionHeader("Autosave")
                        HStack {
                            Text("Interval")
                            TextField("5", text: $autosaveIntervalText)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 48)
                            Text("min (1–60)")
                            Spacer()
                            Text("Files kept")
                            TextField("20", text: $autosaveFileCountText)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 48)
                            Text("(5–99)")
                        }
                        note("Saves the project file to the autosave folder in the project folder. During playback and recording, it waits until they stop.")
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 8) {
                        sectionHeader("Other")
                        HStack {
                            Text("Click volume")
                            Slider(value: $audioEngine.metronomeVolume, in: 0.0...1.0)
                                .frame(width: 150)
                            Text("\(Int(audioEngine.metronomeVolume * 100.0))%")
                                .monospacedDigit()
                                .frame(width: 42, alignment: .trailing)
                        }

                        HStack {
                            Text("Rollback when recording")
                            TextField("2", text: $rollbackBarsText)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 48)
                                .onSubmit {
                                    commitRollbackBars()
                                }
                            Text("bars")
                        }
                        note("In normal recording, the playhead rolls back by this many bars. Recording starts at the current playhead position.")

                        Toggle("Use ARA plug-ins for pitch correction, voice synthesis and more", isOn: $usesARA)
                        note("When off, MyDAW does not open ARA plug-ins. Clips already edited still play their edited sound.")
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 8) {
                        sectionHeader("External Control (AI)")
                        Toggle("Accept commands from AI and other programs", isOn: $externalControlEnabled)
                        note("Lets AI assistants such as Claude operate MyDAW. Commands come only from programs on this Mac. The AI lamp in the transport bar lights while commands arrive.")
                        Toggle("Chat: operate MyDAW without asking", isOn: $chatAutoAllowsMyDAW)
                        note("The built-in chat runs MyDAW commands without the Allow prompt. Other operations, such as editing files or running commands, still ask.")
                        Toggle("Chat: run commands and edit files without asking", isOn: $chatAutoAllowsAll)
                        note("The built-in chat also runs Terminal commands (Bash) and reads, writes and edits files without asking. Claude can then delete or overwrite files on this Mac on its own: turn this on only if you accept that.")
                        Divider()
                            .padding(.vertical, 2)
                        note("Only needed to use MyDAW from Claude Code outside MyDAW (Terminal, VS Code and so on); the built-in chat does not need it. Copies the command that registers MyDAW with Claude Code: paste it in Terminal and run it once.")
                        HStack(spacing: 8) {
                            Button("Copy Command for Claude Code") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(ControlCenter.claudeCodeRegistrationCommand, forType: .string)
                                didCopyRegistrationCommand = true
                            }
                            if didCopyRegistrationCommand {
                                Text("Copied. Paste it in Terminal.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                        if let error = controlCenter.serverError {
                            Text(verbatim: error)
                                .font(.caption)
                                .foregroundColor(.red)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .frame(width: 400, alignment: .topLeading)
            }
            .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                Button("Apply") {
                    commitRecordingCompensation()
                    commitClickTimingOffset()
                    commitRollbackBars()
                    commitAutosaveSettings()
                    projectState.setUsesARA(usesARA)
                    ControlCenter.shared.setEnabled(externalControlEnabled)
                    ChatCenter.shared.setAutoAllowMyDAW(chatAutoAllowsMyDAW)
                    ChatCenter.shared.setAutoAllowAll(chatAutoAllowsAll)
                    let devicesChanged = selectedInputDeviceID != deviceManager.selectedInputDeviceID ||
                        selectedOutputDeviceID != deviceManager.selectedOutputDeviceID
                    let sampleRateChanged = abs(selectedSampleRate - audioEngine.deviceSampleRate) > 0.5
                    let bufferChanged = selectedBufferSize != deviceManager.bufferFrameSize
                    var needsRestart = false
                    if selectedLanguage != AppLanguage.current {
                        AppLanguage.select(selectedLanguage)
                        needsRestart = true
                    }

                    if devicesChanged || sampleRateChanged {
                        let applied = audioEngine.applyAudioDevices(
                            inputDeviceID: selectedInputDeviceID,
                            outputDeviceID: selectedOutputDeviceID,
                            sampleRate: selectedSampleRate,
                            beforeRestart: true
                        )
                        if applied {
                            deviceManager.setSelectedDeviceIDs(
                                input: selectedInputDeviceID,
                                output: selectedOutputDeviceID
                            )
                            needsRestart = true
                        }
                    }
                    if bufferChanged,
                       deviceManager.setBufferFrameSize(selectedBufferSize) {
                        audioEngine.applyInputBufferFrameSize(selectedBufferSize)
                    }
                    dismiss()
                    if needsRestart {
                        onAudioDevicesChanged()
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
    }
}


/// Calls `action` on a double-click inside its frame. The native Slider
/// tracks the mouse itself, so SwiftUI tap gestures on it never fire; this
/// watches the window's mouse-downs instead and consumes the second click,
/// so the slider does not move to the click point after the reset.
private struct DoubleClickMonitor: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> NSView {
        let view = PassThroughView()
        context.coordinator.view = view
        context.coordinator.startMonitoring()
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.action = action
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stopMonitoring()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(action: action)
    }

    private final class PassThroughView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    final class Coordinator {
        weak var view: NSView?
        var action: () -> Void
        private var monitor: Any?

        init(action: @escaping () -> Void) {
            self.action = action
        }

        func startMonitoring() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                guard let self,
                      event.clickCount == 2,
                      !ClipStretcher.isRunning,
                      let view = self.view,
                      let window = view.window,
                      event.window === window,
                      view.bounds.contains(view.convert(event.locationInWindow, from: nil)) else {
                    return event
                }
                self.action()
                return nil
            }
        }

        func stopMonitoring() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }
}

/// The transport bar's "AI" lamp: shown while external control is on, lit
/// while commands arrive. A click shows the recent commands. It observes only
/// the control objects, so a command redraws the lamp and nothing else.
private struct ControlLampView: View {
    @ObservedObject var controlCenter: ControlCenter
    @ObservedObject var activity: ControlActivity
    @State private var isShowingLog = false

    var body: some View {
        if controlCenter.isEnabled {
            Button(action: { isShowingLog.toggle() }) {
                Text(verbatim: "AI")
                    .font(.system(size: 10, weight: .heavy, design: .rounded))
                    .foregroundColor(activity.isLit ? .black : (controlCenter.serverError == nil ? .cyan : .red))
                    .frame(width: 28, height: 24)
                    .background(activity.isLit ? Color.cyan : Color.white.opacity(0.08))
                    .cornerRadius(4)
            }
            .buttonStyle(PlainButtonStyle())
            .help("External control is on. Click to see recent commands.")
            .popover(isPresented: $isShowingLog, arrowEdge: .bottom) {
                ControlLogView(activity: activity)
            }
        }
    }
}

private struct ControlLogView: View {
    @ObservedObject var activity: ControlActivity

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Recent External Commands")
                .font(.headline)
            if activity.entries.isEmpty {
                Text("No commands yet.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(activity.entries.reversed()) { entry in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(verbatim: Self.timeFormatter.string(from: entry.date))
                                    .foregroundColor(.secondary)
                                Image(systemName: entry.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                                    .foregroundColor(entry.ok ? .green : .red)
                                Text(verbatim: entry.method)
                                    .fontWeight(.semibold)
                                Text(verbatim: entry.detail)
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                            .font(.system(size: 11, design: .monospaced))
                        }
                    }
                }
                .frame(maxHeight: 320)
            }
        }
        .padding(14)
        .frame(width: 460)
    }
}
