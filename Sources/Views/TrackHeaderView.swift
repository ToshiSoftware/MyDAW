import SwiftUI

/// Draws `content` lit, or, while `isActive`, alternately lit and unlit
/// every half second (the R and P buttons and the punch bar while recording).
/// Every blinking view switches together: the updates fall on the same
/// half-second boundaries of the clock, and the phase is read from it.
struct Blinking<Content: View>: View {
    let isActive: Bool
    @ViewBuilder let content: (_ isLit: Bool) -> Content

    private static var schedule: PeriodicTimelineSchedule {
        .periodic(from: Date(timeIntervalSinceReferenceDate: 0), by: 0.5)
    }

    var body: some View {
        if isActive {
            TimelineView(Self.schedule) { context in
                // The small margin keeps an update that lands a hair before
                // a boundary in the new phase.
                let halfSeconds = Int((context.date.timeIntervalSinceReferenceDate * 2.0 + 0.01).rounded(.down))
                content(halfSeconds % 2 == 0)
            }
        } else {
            content(true)
        }
    }
}

/// The R button face: blinking red while armed and standing by, lit red
/// while this track records.
struct RecordArmLabel: View {
    let isArmed: Bool
    let isRecording: Bool

    var body: some View {
        Blinking(isActive: isArmed && !isRecording) { isLit in
            face(redOpacity: isLit ? 1.0 : 0.35)
        }
    }

    private func face(redOpacity: Double) -> some View {
        Text("R")
            .font(.system(size: 11, weight: .black))
            .foregroundColor(isArmed ? .white : .red.opacity(0.7))
            .frame(width: 22, height: 20)
            .background(
                isArmed
                    ? Color.red.opacity(redOpacity)
                    : Color.white.opacity(0.08)
            )
            .cornerRadius(3)
            .overlay(
                RoundedRectangle(cornerRadius: 3)
                    .stroke(Color.red.opacity(isArmed ? 1.0 : 0.4), lineWidth: 1)
            )
    }
}

public struct TrackHeaderView: View {
    /// Zoom and track height: observed so this view follows them (see
    /// `ProjectState.timelineGeometry`).
    @EnvironmentObject var timelineGeometry: TimelineGeometry
    @ObservedObject public var track: AudioTrack
    @ObservedObject public var projectState: ProjectState
    /// Observed on its own: a selection change redraws the headers only.
    @ObservedObject var trackSelection: TrackSelection
    private var isSelected: Bool { trackSelection.currentTrackID == track.id }
    /// True while the transport records; an armed track's channel mode is
    /// then fixed, since it sets how many input channels are captured.
    public let isRecording: Bool

    @State private var isShowingColorPalette = false
    @State private var isEditingName: Bool = false
    @State private var resizeStartHeight: CGFloat?

    public init(track: AudioTrack, projectState: ProjectState, isRecording: Bool = false) {
        self.track = track
        self.projectState = projectState
        self.trackSelection = projectState.trackSelection
        self.isRecording = isRecording
    }

    /// The header's background while the track is not armed.
    private var unarmedBackground: Color {
        isSelected
            ? Color(red: 0.18, green: 0.20, blue: 0.24)
            : Color(red: 0.13, green: 0.14, blue: 0.16)
    }

    /// Under the buttons that keep their colour on an armed track, whose
    /// header is red (red on the input button means a missing input).
    private var buttonBase: Color {
        track.isAudioRecordArmed ? unarmedBackground : .clear
    }

    private var isChannelModeLocked: Bool {
        (isRecording || projectState.audioEngine.isRecordingLocked) && track.isRecordArmed
    }

    /// While a take is recorded (and finalized), R, the armed track's input
    /// and its delete button cannot be used.
    private var isRecordLocked: Bool {
        projectState.audioEngine.isRecordingLocked
    }

    /// Height a track's row is drawn at with the track height zoom at `scale`.
    /// A take (half a track) or a row made low is never drawn below the
    /// shortest row, however small the scale; its own height stays as it is.
    public static func rowHeight(for track: AudioTrack, scale: CGFloat) -> CGFloat {
        max(minimumRowHeight, track.trackHeight * scale)
    }

    /// Where a drag of the row's bottom edge starts: the drawn height, in
    /// `trackHeight` units.
    static func resizeStartHeight(for track: AudioTrack, scale: CGFloat) -> CGFloat {
        max(track.trackHeight, minimumRowHeight / max(scale, 0.01))
    }

    /// Shortest drawn row: top padding 3 + name row 20 + gap 1 + resize
    /// handle 4. The name, R / M / S / I and ✕ are shown at this height.
    public static let minimumRowHeight: CGFloat = 28.0

    /// Shortest drawn row that still shows the second row of buttons: top
    /// padding 3 + name row 20 + spacing 5 + second row 20 + gap 4 + resize
    /// handle 4. The level meter below them may be cut off. Below this
    /// height only the name row is shown.
    public static let controlsRowHeight: CGFloat = 56.0

    /// Whether the row is tall enough for the second row and the meter.
    private var showsControls: Bool {
        Self.rowHeight(for: track, scale: projectState.trackHeightScale) >= Self.controlsRowHeight - 0.5
    }

    public var body: some View {
        HStack(spacing: 0) {
            // Track Color Bar: click to pick a colour
            Rectangle()
                .fill(track.color)
                .frame(width: 6)
                .padding(.trailing, 6)
                .contentShape(Rectangle())
                .onTapGesture { isShowingColorPalette = true }
                .trackRowHelp("Change track color")
                .popover(isPresented: $isShowingColorPalette, arrowEdge: .trailing) {
                    TrackColorPalette(color: $track.color) {
                        isShowingColorPalette = false
                    }
                }
                .padding(.trailing, -6)

            VStack(alignment: .leading, spacing: 5) {
                // Top row: name, R / M / S / I and delete. All of it shows at
                // the smallest row height.
                HStack(spacing: 5) {
                    if track.kind.holdsAudioClips, let folder = projectState.folder(withID: track.folderID) {
                        GroupMark(folder: folder)
                    }

                    if isEditingName {
                        TextField("Track Name", text: $track.name, onCommit: {
                            isEditingName = false
                        })
                        .textFieldStyle(PlainTextFieldStyle())
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 4)
                        .background(Color.black.opacity(0.3))
                        .cornerRadius(3)
                    } else {
                        // The current track's name is shown reversed, as in the mixer.
                        Text(track.name)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(isSelected ? .black : .white)
                            .lineLimit(1)
                            .padding(.horizontal, 4)
                            .background(isSelected ? Color.white : Color.clear)
                            .cornerRadius(3)
                            .padding(.horizontal, -4)
                            .onTapGesture(count: 2) {
                                isEditingName = true
                            }
                    }

                    Spacer(minLength: 4)

                    // Record Arm [R] (Record Mode vs Playback Mode)
                    Button(action: {
                        projectState.toggleRecordArm(for: track)
                    }) {
                        RecordArmLabel(
                            isArmed: track.isRecordArmed,
                            isRecording: isRecording && track.isRecordArmed
                        )
                    }
                    .buttonStyle(PlainButtonStyle())
                    // A track in take mode records into its takes only.
                    .disabled(isRecordLocked || track.hasTakes)
                    // An armed track keeps its red light while it records.
                    .opacity((isRecordLocked || track.hasTakes) && !track.isRecordArmed ? 0.5 : 1.0)
                    .trackRowHelp(track.hasTakes
                        ? "Arm a take's R to record"
                        : (track.isRecordArmed ? "Recording Mode (Armed)" : "Playback Mode (Click to Arm Record)"))

                    // Mute [M]
                    Button(action: {
                        projectState.toggleMute(for: track)
                    }) {
                        HeaderToggleLabel(
                            title: "M",
                            isOn: track.isMuted,
                            isHeldByFolder: track.isMutedByFolder,
                            color: .cyan
                        )
                    }
                    .buttonStyle(PlainButtonStyle())
                    .disabled(track.isMutedByFolder)
                    .trackRowHelp(track.isMutedByFolder ? "Muted by the folder" : "Mute Track")

                    // Solo [S]
                    Button(action: {
                        projectState.toggleSolo(for: track)
                    }) {
                        HeaderToggleLabel(
                            title: "S",
                            isOn: track.isSoloed,
                            isHeldByFolder: track.isSoloedByFolder,
                            color: .yellow
                        )
                    }
                    .buttonStyle(PlainButtonStyle())
                    .disabled(track.isSoloedByFolder)
                    .trackRowHelp(track.isSoloedByFolder ? "Soloed by the folder" : "Solo Track")

                    // Input Monitor [I]: live input through this track's mixer
                    // while armed. An armed instrument track always plays the
                    // keyboard, so it has no I.
                    if track.kind == .audio {
                    Button(action: {
                        projectState.toggleInputMonitoring(for: track)
                    }) {
                        let isHearing = track.isInputMonitoring && track.isRecordArmed
                        Text("I")
                            .font(.system(size: 11, weight: .black))
                            .foregroundColor(isHearing ? .black : .green.opacity(track.isInputMonitoring ? 1.0 : 0.7))
                            .frame(width: 22, height: 20)
                            .background(
                                isHearing
                                    ? Color.green
                                    : Color.white.opacity(0.08)
                            )
                            .cornerRadius(3)
                            .overlay(
                                RoundedRectangle(cornerRadius: 3)
                                    .stroke(Color.green.opacity(track.isInputMonitoring ? 1.0 : 0.0), lineWidth: 1)
                            )
                    }
                    .buttonStyle(PlainButtonStyle())
                    .trackRowHelp(track.isInputMonitoring
                        ? (track.isRecordArmed ? "Input Monitoring (On)" : "Input Monitoring (active when Record is armed)")
                        : "Input Monitoring (Off)")
                    } else {
                        // Keeps R / M / S in line with the audio tracks'.
                        Color.clear.frame(width: 22, height: 20)
                    }

                    // Delete Track Button
                    Button(action: {
                        projectState.confirmDeleteTrack(id: track.id)
                    }) {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(.white.opacity(0.4))
                    }
                    .buttonStyle(PlainButtonStyle())
                    .disabled(isRecordLocked && track.isRecordArmed)
                    .padding(.leading, 2)
                }
                .frame(height: 20)

                // Second row: takes, Mono / Stereo, automation & input selector
                if showsControls {
                HStack(spacing: 4) {
                    // Instrument tracks are stereo and have no takes.
                    if track.kind == .audio {
                    TakeModeControls(track: track, projectState: projectState, buttonBase: buttonBase)
                    Menu {
                        Button("Mono") { projectState.setInputRouting(for: track, channelMode: .mono) }
                        Button("Stereo") { projectState.setInputRouting(for: track, channelMode: .stereo) }
                    } label: {
                        Text(track.channelMode == .mono ? LocalizedStringKey("Mono") : LocalizedStringKey("Stereo"))
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.white.opacity(isChannelModeLocked ? 0.35 : 0.8))
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 4)
                            .frame(height: 16)
                            .background(Color.white.opacity(isChannelModeLocked ? 0.06 : 0.15))
                            .background(buttonBase)
                            .cornerRadius(3)
                    }
                    .menuStyle(BorderlessButtonMenuStyle())
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(isChannelModeLocked)
                    }

                    // Volume Automation [A]: the blue line in this track's lane.
                    Button(action: {
                        projectState.toggleVolumeAutomation(for: track)
                    }) {
                        HeaderToggleLabel(
                            title: "A",
                            isOn: track.isVolumeAutomationEnabled,
                            color: Color(red: 0.25, green: 0.62, blue: 1.0)
                        )
                    }
                    .buttonStyle(PlainButtonStyle())
                    .trackRowHelp("Volume Automation")

                    VolumeAutomationReadout(clock: projectState.audioEngine.transportClock, owner: track)
                        .trackRowHelp("Automation gain at the playhead")

                    Spacer(minLength: 0)

                    if track.kind == .instrument {
                        InstrumentSelector(track: track, projectState: projectState)
                    } else {
                    InputChannelSelector(track: track, projectState: projectState)
                        .disabled(isRecordLocked && track.isRecordArmed)
                        // Drawn outside its bounds, so the name keeps its room.
                        .background(
                            RoundedRectangle(cornerRadius: 3)
                                .fill(Color.white.opacity(0.08))
                                .background(buttonBase.cornerRadius(3))
                                .padding(.horizontal, -3)
                                .padding(.vertical, -2)
                        )
                    }
                }
                .frame(height: 20)

                // AppKit: its 30 Hz updates stay out of SwiftUI.
                LevelMeterView(meter: track.meter, isRecordArmed: track.isAudioRecordArmed)
                }

            }
            .padding(.horizontal, 8)
            .padding(.top, 3)
            .padding(.bottom, 6)
            // minHeight 0 lets the frame be shorter than its content, so the
            // content stays pinned to the top and only the meter is cut off.
            .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
        }
        .frame(width: ArrangerLayout.headerWidth, height: Self.rowHeight(for: track, scale: projectState.trackHeightScale))
        .clipped()
        // An armed track (standing by to record) is tinted red.
        .background(
            track.isRecordArmed
                ? (isSelected
                    ? Color(red: 0.30, green: 0.15, blue: 0.17)
                    : Color(red: 0.24, green: 0.11, blue: 0.12))
                : unarmedBackground
        )
        .overlay(
            Rectangle()
                .stroke(Color.white.opacity(0.08), lineWidth: 0.5)
        )
        .onTapGesture {
            projectState.selectedTrackId = track.id
        }
        .overlay(alignment: .bottom) {
            // Opaque, so a meter cut off at the row's bottom stays hidden
            // under the border instead of showing through it.
            Rectangle()
                .fill(Color(white: 0.29))
                .frame(height: 4)
                .overlay(
                    // AppKit handle: shows the resize cursor and measures the
                    // drag in screen space, so the moving edge doesn't skew it.
                    VerticalResizeHandle(
                        onBegin: {
                            resizeStartHeight = Self.resizeStartHeight(for: track, scale: projectState.trackHeightScale)
                        },
                        onDrag: { translation in
                            // The row is drawn at trackHeight × scale, so undo
                            // the scale to keep the edge under the pointer.
                            let scale = max(projectState.trackHeightScale, 0.01)
                            track.trackHeight = max(
                                Self.minimumRowHeight / scale,
                                (resizeStartHeight ?? track.trackHeight) + translation / scale
                            )
                        },
                        onEnd: {
                            resizeStartHeight = nil
                        }
                    )
                )
                .trackRowHelp("Resize track height")
        }
    }
}



/// The input channel menu of an audio track. An input the audio device does
/// not have is shown in red with a warning mark.
private struct InputChannelSelector: View {
    @ObservedObject var track: AudioTrack
    @ObservedObject var projectState: ProjectState

    var body: some View {
        if projectState.audioEngine.hasInput(for: track) {
            Menu {
                choices
            } label: {
                HStack(spacing: 2) {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 8))
                    Text(projectState.inputName(for: track))
                        .font(.system(size: 9, weight: .medium))
                }
            }
            .menuStyle(BorderlessButtonMenuStyle())
            .trackRowHelp("Input channel")
        } else {
            // The borderless menu style ignores the label's colors.
            Menu {
                choices
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9))
                    Text(projectState.inputName(for: track))
                        .font(.system(size: 9, weight: .bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 7, weight: .bold))
                }
                .foregroundColor(Color(red: 1.0, green: 0.35, blue: 0.3))
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .trackRowHelp("The audio device does not have this input. Choose another one to record.")
        }
    }

    private var choices: some View {
        ForEach(projectState.deviceManager.channels(for: track.channelMode)) { option in
            Button(option.name) {
                projectState.setInputRouting(for: track, inputChannelIndex: option.channelOffset)
            }
        }
    }
}

/// Face of a header's M or S button: lit in its colour when on, and lit grey
/// while the track's folder holds it on (when it cannot be pressed).
/// The instrument of an instrument track: its name opens the plug-in's
/// window, the arrow chooses another instrument (only while stopped).
private struct InstrumentSelector: View {
    @ObservedObject var track: AudioTrack
    @ObservedObject var projectState: ProjectState
    @ObservedObject private var pluginManager: PluginManager

    init(track: AudioTrack, projectState: ProjectState) {
        self.track = track
        self.projectState = projectState
        self.pluginManager = projectState.pluginManager
    }

    var body: some View {
        HStack(spacing: 1) {
            Button(action: { projectState.openInstrumentUI(for: track) }) {
                HStack(spacing: 2) {
                    Image(systemName: "pianokeys")
                        .font(.system(size: 8))
                    Text(label)
                        .font(.system(size: 9, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .foregroundColor(track.isRecordArmed ? .orange : .white.opacity(0.7))
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .background(Color.white.opacity(0.08))
                .cornerRadius(3)
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(track.instrument == nil)
            .trackRowHelp("Show Instrument")

            Menu {
                ForEach(pluginManager.availableInstruments) { instrument in
                    Button(instrument.name) { projectState.setInstrument(instrument, for: track) }
                }
                if track.instrument != nil {
                    Divider()
                    Button("No Instrument") { projectState.setInstrument(nil, for: track) }
                }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundColor(.white.opacity(0.7))
            }
            .menuStyle(BorderlessButtonMenuStyle())
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(!projectState.canChangeInstrument)
            .trackRowHelp("Choose Instrument")
        }
    }

    private var label: String {
        if track.isInstrumentLoading { return String(localized: "Loading…") }
        guard let instrument = track.instrument else { return String(localized: "No Instrument") }
        return projectState.audioEngine.isPluginUnavailable(instrument.id)
            ? String(localized: "\(ProjectState.trackName(forInstrument: instrument)) (unavailable)")
            : ProjectState.trackName(forInstrument: instrument)
    }
}

struct HeaderToggleLabel: View {
    let title: LocalizedStringKey
    let isOn: Bool
    var isHeldByFolder = false
    let color: Color

    var body: some View {
        let isLit = isOn || isHeldByFolder
        Text(title)
            .font(.system(size: 11, weight: .black))
            .foregroundColor(isLit ? .black : color.opacity(0.7))
            .frame(width: 22, height: 20)
            .background(
                isHeldByFolder
                    ? Color(white: 0.55)
                    : (isOn ? color : Color.white.opacity(0.08))
            )
            .cornerRadius(3)
    }
}

/// Preset swatches plus the system picker for any other colour.
struct TrackColorPalette: View {
    @Binding var color: Color
    let onDone: () -> Void

    static let presets: [Color] = [
        Color(red: 0.20, green: 0.60, blue: 1.00), Color(red: 0.35, green: 0.80, blue: 0.95),
        Color(red: 0.25, green: 0.85, blue: 0.60), Color(red: 0.55, green: 0.85, blue: 0.25),
        Color(red: 0.95, green: 0.85, blue: 0.25), Color(red: 1.00, green: 0.65, blue: 0.15),
        Color(red: 1.00, green: 0.45, blue: 0.20), Color(red: 0.90, green: 0.35, blue: 0.45),
        Color(red: 0.95, green: 0.30, blue: 0.70), Color(red: 0.70, green: 0.45, blue: 0.95),
        Color(red: 0.45, green: 0.45, blue: 0.95), Color(red: 0.60, green: 0.40, blue: 0.25),
        Color(red: 0.55, green: 0.65, blue: 0.70), Color(red: 0.80, green: 0.80, blue: 0.80),
        Color(red: 0.40, green: 0.70, blue: 0.55), Color(red: 0.85, green: 0.55, blue: 0.55),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(22), spacing: 6), count: 4), spacing: 6) {
                ForEach(Array(Self.presets.enumerated()), id: \.offset) { _, swatch in
                    RoundedRectangle(cornerRadius: 4)
                        .fill(swatch)
                        .frame(width: 22, height: 22)
                        .overlay(
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(Color.white, lineWidth: isSelected(swatch) ? 2 : 0)
                        )
                        .onTapGesture {
                            color = swatch
                            onDone()
                        }
                }
            }
            ColorPicker("Custom…", selection: $color, supportsOpacity: false)
                .font(.system(size: 11))
        }
        .padding(10)
    }

    private func isSelected(_ swatch: Color) -> Bool {
        NSColor(swatch).usingColorSpace(.sRGB) == NSColor(color).usingColorSpace(.sRGB)
    }
}
