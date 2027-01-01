import SwiftUI
import AppKit

public struct MainDAWView: View {
    @ObservedObject private var projectState: ProjectState
    @State private var didInitializePlayhead = false
    /// Current height of the tracks area, which the mixer may take from
    /// down to `minimumArrangerHeight` when it is resized upward.
    @State private var arrangerHeight: CGFloat = 0
    /// The chat overlay starts below the transport bar.
    @State private var transportBarHeight: CGFloat = 44

    static let minimumArrangerHeight: CGFloat = 180

    public init(projectState: ProjectState) {
        self.projectState = projectState
    }

    public var body: some View {
        VStack(spacing: 0) {
            // 1. Top Transport Bar
            TransportBarView(
                audioEngine: projectState.audioEngine,
                projectState: projectState
            )
            .environmentObject(projectState.timelineGeometry)
            .background(GeometryReader { geometry in
                Color.clear
                    .onAppear { transportBarHeight = geometry.size.height }
                    .onChange(of: geometry.size.height) { transportBarHeight = $0 }
            })

            // 2. Center Arranger & Tracks View (and the chat as a side panel)
            HStack(spacing: 0) {
            VStack(spacing: 0) {
            ArrangerView(
                projectState: projectState,
                audioEngine: projectState.audioEngine
            )
            .environmentObject(projectState.timelineGeometry)
            .environmentObject(projectState.waveformDrawWindow)
            .frame(minHeight: Self.minimumArrangerHeight, maxHeight: .infinity)
            .background(GeometryReader { geometry in
                Color.clear
                    .onAppear { arrangerHeight = geometry.size.height }
                    .onChange(of: geometry.size.height) { arrangerHeight = $0 }
            })

            MixerView(
                projectState: projectState,
                growthLimit: Double(max(0, arrangerHeight - Self.minimumArrangerHeight))
            )
                .layoutPriority(1)
            }
            ChatOverlayHost(chat: ChatCenter.shared, layout: .docked)
            }

            // 3. Bottom Status Bar
            HStack(spacing: 16) {
                // Audio Engine & Device status
                HStack(spacing: 6) {
                    Circle()
                        .fill(projectState.audioEngine.isAudioInputActive ? Color.green : Color.red)
                        .frame(width: 7, height: 7)
                    Text("\(projectState.deviceManager.deviceName) (\(projectState.deviceManager.hardwareInputChannelCount) In)")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.white.opacity(0.85))
                }

                Divider()
                    .frame(height: 12)
                    .background(Color.white.opacity(0.15))

                // MIDI devices and receive light
                Button { projectState.audioEngine.midiMonitor.toggle() } label: {
                    MIDIInputIndicator(status: projectState.audioEngine.midiInputStatus)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Click to show the MIDI monitor")

                Divider()
                    .frame(height: 12)
                    .background(Color.white.opacity(0.15))

                // Audio processing load and dropout mark
                // AppKit: its 10 Hz updates stay out of SwiftUI.
                AudioLoadIndicator(monitor: projectState.audioEngine.loadMonitor)

                Spacer()

                // Keyboard shortcuts guide
                HStack(spacing: 12) {
                    Text("Space: Play/Stop")
                    Text("Rewind: |<<")
                    Text("[R]: Arm Record")
                }
                .font(.system(size: 9, weight: .regular))
                .foregroundColor(.white.opacity(0.4))
            }
            .padding(.horizontal, 12)
            .frame(height: 24)
            .background(Color(red: 0.12, green: 0.13, blue: 0.15))
            .overlay(
                Rectangle()
                    .stroke(Color.white.opacity(0.08), lineWidth: 0.5)
            )
        }
        .frame(minWidth: 800)
        .background(Color(red: 0.10, green: 0.11, blue: 0.13))
        .preferredColorScheme(.dark)
        .background(WindowCloseHandler(projectState: projectState))
        .background(TitleBarZoomHandler())
        .overlay {
            // The open project's name, centred in the title bar strip above
            // the transport bar (the window's own title is hidden).
            // The content starts just below the strip, so its distance from
            // the window top is the strip's height (0 in full screen).
            GeometryReader { geometry in
                let stripHeight = geometry.frame(in: .global).minY
                if let projectName = projectState.openProjectName, stripHeight > 0 {
                    Text(projectName)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white.opacity(0.75))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 90)
                        .frame(width: geometry.size.width, height: stripHeight)
                        .offset(y: -stripHeight)
                }
            }
            .allowsHitTesting(false)
        }
        .sheet(isPresented: $projectState.isShowingMasterExportDialog) {
            MasterExportDialog(projectState: projectState)
        }
        .overlay {
            // Removed (not just hidden) when done, so it cannot sit over the
            // controls and affect their tooltips.
            if projectState.isShowingStartupLog {
                StartupLogDialog(logs: projectState.startupLog)
            }
        }
        .overlay {
            if let message = projectState.saveConfirmationMessage {
                ZStack {
                    Color.black.opacity(0.28)
                    Text(message)
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 28)
                        .padding(.vertical, 18)
                        .background(Color.black.opacity(0.8))
                        .cornerRadius(8)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .overlay {
            if !projectState.isProjectOpen {
                ProjectSelectionView(
                    onCreate: {
                        DispatchQueue.main.async {
                            _ = projectState.createNewProject()
                        }
                    },
                    onOpen: {
                        DispatchQueue.main.async {
                            projectState.loadProject()
                        }
                    },
                    onOpenRecent: { entry in
                        DispatchQueue.main.async {
                            projectState.openRecentProject(entry)
                        }
                    }
                )
            }
        }
        // The built-in chat, over the right side below the transport bar.
        .overlay(alignment: .topTrailing) {
            ChatOverlayHost(chat: ChatCenter.shared, layout: .overlay)
                .padding(.top, transportBarHeight)
        }
        // SwiftUI registers tooltip areas when the layout changes. Removing a
        // full-window overlay (start screen, plug-in scan log) leaves the
        // controls' layout unchanged, so their tooltips stay inactive until
        // the window is resized. Do the equivalent of a resize at those points.
        .onChange(of: projectState.isProjectOpen) { isOpen in
            if isOpen { refreshToolTips() }
        }
        .onChange(of: projectState.isShowingStartupLog) { isShowing in
            if !isShowing { refreshToolTips() }
        }
        .background(
            SpacebarHandler {
                guard !projectState.isShowingMasterExportDialog else { return }
                projectState.toggleTransport(recordArmedTracks: false)
            } rewind: {
                guard !projectState.isShowingMasterExportDialog else { return }
                projectState.rewindToSongStart()
            } record: {
                // Same as the record (red circle) button.
                guard !projectState.isShowingMasterExportDialog else { return }
                projectState.toggleTransport(recordArmedTracks: true)
            } undo: {
                guard !projectState.isShowingMasterExportDialog else { return }
                projectState.undo()
            } redo: {
                guard !projectState.isShowingMasterExportDialog else { return }
                projectState.redo()
            } edit: { command in
                guard !projectState.isShowingMasterExportDialog else { return }
                // The piano roll takes the edit keys while it has the keyboard.
                let pianoRoll = projectState.pianoRoll
                switch command {
                case .cut: if !pianoRoll.handle(cut: true) { projectState.cutSelection() }
                case .copy: if !pianoRoll.handle(copy: true) { projectState.copySelection() }
                case .paste: if !pianoRoll.handle(paste: true) { projectState.paste() }
                case .selectAll: if !pianoRoll.handle(selectAll: true) { projectState.selectAllClips() }
                case .clearSelection:
                    if !pianoRoll.handle(clear: true) {
                        projectState.clearSelection()
                        projectState.clearChordSelection()
                    }
                case .toggleMute: if !pianoRoll.handle(toggleMute: true) { projectState.toggleMuteSelectedClips() }
                case .delete:
                    guard !projectState.audioEngine.isRecording else { return }
                    if !pianoRoll.handle(delete: true), !projectState.deleteSelectedChords() {
                        projectState.deleteSelection()
                    }
                // Clip commands; the piano roll has only the duplicate, so the
                // others do nothing while it has the keyboard.
                case .split: if !pianoRoll.hasKeyboard { projectState.splitSelectionAtPlayhead() }
                case .duplicate:
                    if pianoRoll.hasKeyboard {
                        pianoRoll.duplicateSelection()
                    } else {
                        projectState.duplicateSelectedClips()
                    }
                case .merge: if !pianoRoll.hasKeyboard { projectState.mergeSelectedMIDIClips() }
                }
            }
        )
        .onAppear {
            guard !didInitializePlayhead else { return }
            didInitializePlayhead = true
            projectState.notifyRelaunchingProcess()
            projectState.audioEngine.rewind(tracks: projectState.tracks)
            DispatchQueue.main.async {
                projectState.reportAbnormalEndOrOpenLaunchProject()
            }
        }
    }
}

extension MainDAWView {
    /// Nudges the window width by one point and back, which makes AppKit and
    /// SwiftUI re-register the tooltip areas just as a manual resize does.
    fileprivate func refreshToolTips() {
        DispatchQueue.main.async {
            // Only the main window (plug-in windows are titled after the plug-in).
            for window in NSApp.windows where window.isVisible && window.title.hasPrefix("MyDAW") {
                let frame = window.frame
                var nudged = frame
                nudged.size.width += 1
                window.setFrame(nudged, display: false)
                window.setFrame(frame, display: true)
            }
        }
    }
}

private struct StartupLogDialog: View {
    let logs: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
                HStack {
                    ProgressView()
                        .controlSize(.small)
                    Text("Scanning for plug-ins")
                        .font(.headline)
                }

                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(logs.enumerated()), id: \.offset) { index, log in
                                Text(log)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id(index)
                            }
                        }
                    }
                    .frame(height: 190)
                    .onChange(of: logs.count) { _ in
                        if let lastIndex = logs.indices.last {
                            proxy.scrollTo(lastIndex, anchor: .bottom)
                        }
                    }
                }
        }
        .padding(20)
        .frame(width: 520, height: 280)
        .background(Color.black)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.white.opacity(0.45), lineWidth: 1)
        )
        .interactiveDismissDisabled(true)
        .onAppear {
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

private struct MasterExportDialog: View {
    @ObservedObject var projectState: ProjectState
    @Environment(\.dismiss) private var dismiss
    @State private var startText: String
    @State private var endText: String
    private let isMP3Available = ExportEncoder.isMP3Available

    init(projectState: ProjectState) {
        self.projectState = projectState
        let range = projectState.masterExportDefaultRange
        _startText = State(initialValue: String(format: "%.3f", range.start))
        _endText = State(initialValue: String(format: "%.3f", range.end))
    }

    private var settings: Binding<ExportSettings> { $projectState.masterExportSettings }

    private var isBusy: Bool { projectState.isExportingMasterMix }
    private var exportStageText: LocalizedStringKey {
        switch projectState.masterExportStage {
        case .loadingInstruments: return "Waiting for the instruments' sounds to load…"
        case .capturing: return "Exporting master mix…"
        case .converting: return "Converting…"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Export Master Mix")
                .font(.headline)

            Text(projectState.masterExportSettings.rendersInRealTime
                ? "The master output is rendered in real time, then converted to the chosen format."
                : "The master output is rendered offline (without playing it), then converted to the chosen format.")
                .font(.caption)
                .foregroundColor(.secondary)

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 10) {
                GridRow {
                    label("File name")
                    HStack(spacing: 4) {
                        TextField("", text: $projectState.masterExportBaseName)
                            .textFieldStyle(.roundedBorder)
                        Text(".\(projectState.masterExportSettings.format.fileExtension)")
                            .foregroundColor(.secondary)
                    }
                }
                GridRow {
                    label("Folder")
                    HStack(spacing: 6) {
                        Text(projectState.masterExportFolder.path)
                            .font(.system(size: 11, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(projectState.masterExportFolder.path)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(5)
                            .background(Color.black.opacity(0.15))
                            .cornerRadius(4)
                        Button("Change…") {
                            projectState.chooseMasterExportFolder()
                        }
                    }
                }

                Divider().gridCellColumns(2)

                GridRow {
                    label("Rendering")
                    Picker("", selection: settings.rendersInRealTime) {
                        Text("Offline").tag(false)
                        Text("Real time").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .help("Offline is faster and silent. Choose Real time if a plug-in sounds wrong or is missing in the file.")
                }
                GridRow {
                    label("Format")
                    Picker("", selection: settings.format) {
                        Text("WAV").tag(ExportSettings.FileFormat.wav)
                        Text("MP3").tag(ExportSettings.FileFormat.mp3)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
                if !isMP3Available {
                    GridRow {
                        Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                        Text("MP3 is not available: the encoder library is missing.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                GridRow {
                    label("Sample rate")
                    Picker("", selection: settings.sampleRate) {
                        ForEach(sampleRates, id: \.self) { rate in
                            Text(sampleRateLabel(rate)).tag(rate)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
                switch projectState.masterExportSettings.format {
                case .wav:
                    GridRow {
                        label("Bit depth")
                        Picker("", selection: settings.wavBitDepth) {
                            ForEach(ExportSettings.wavBitDepths, id: \.self) { depth in
                                Text("\(depth) bit").tag(depth)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }
                case .mp3:
                    GridRow {
                        label("Mode")
                        Picker("", selection: settings.mp3Mode) {
                            Text("Constant").tag(ExportSettings.MP3Mode.constant)
                            Text("VBR").tag(ExportSettings.MP3Mode.variable)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }
                    switch projectState.masterExportSettings.mp3Mode {
                    case .constant:
                        GridRow {
                            label("Bitrate")
                            Picker("", selection: settings.mp3Bitrate) {
                                ForEach(ExportSettings.mp3Bitrates, id: \.self) { bitrate in
                                    Text("\(bitrate) kbps").tag(bitrate)
                                }
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                    case .variable:
                        GridRow {
                            label("Quality")
                            Picker("", selection: settings.mp3VBRQuality) {
                                Text("High (V0)").tag(ExportSettings.MP3VBRQuality.v0)
                                Text("Standard (V2)").tag(ExportSettings.MP3VBRQuality.v2)
                                Text("Low (V4)").tag(ExportSettings.MP3VBRQuality.v4)
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                    }
                }

                Divider().gridCellColumns(2)

                GridRow {
                    label("Start (seconds)")
                    TextField("0.000", text: $startText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 110)
                }
                GridRow {
                    label("End (seconds)")
                    TextField("0.000", text: $endText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 110)
                }
            }
            .disabled(isBusy)

            if isBusy {
                ProgressView(value: projectState.masterExportProgress) {
                    Text(exportStageText)
                        .font(.caption)
                }
                .controlSize(.small)
            } else if let error = projectState.masterExportError {
                Text("Export failed: \(error)")
                    .font(.caption)
                    .foregroundColor(.red)
            } else if projectState.masterExportCompleted {
                Text("Export completed successfully.")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.green)
            }

            HStack {
                Spacer()
                Button(projectState.masterExportCompleted ? "Close" : "Cancel") {
                    if projectState.isExportingMasterMix {
                        projectState.cancelMasterExport()
                    } else {
                        dismiss()
                    }
                }
                    .keyboardShortcut(projectState.masterExportCompleted ? .defaultAction : .cancelAction)
                Button("Export") {
                    guard let start = Double(startText),
                          let end = Double(endText),
                          start >= 0.0,
                          end > start,
                          end <= ProjectFileLimits.maximumSeconds else { return }
                    projectState.exportMasterMix(startTime: start, endTime: end)
                }
                .disabled(isBusy || projectState.masterExportCompleted
                    || (projectState.masterExportSettings.format == .mp3 && !isMP3Available))
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 460)
        .onChange(of: projectState.masterExportSettings) { _ in
            // Any change (e.g. MP3 with 96 kHz) is pulled back to a valid
            // choice, and a finished export can be done again.
            var normalized = projectState.masterExportSettings
            normalized.normalize()
            if normalized != projectState.masterExportSettings {
                projectState.masterExportSettings = normalized
            }
            projectState.masterExportCompleted = false
        }
        .onChange(of: projectState.masterExportBaseName) { _ in
            projectState.masterExportCompleted = false
        }
    }

    private var sampleRates: [Double] {
        projectState.masterExportSettings.format == .mp3 ? ExportSettings.mp3SampleRates : ExportSettings.sampleRates
    }

    private func sampleRateLabel(_ rate: Double) -> String {
        rate.truncatingRemainder(dividingBy: 1000) == 0
            ? "\(Int(rate / 1000)) kHz"
            : String(format: "%.1f kHz", rate / 1000)
    }

    private func label(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .font(.caption.weight(.semibold))
            .gridColumnAlignment(.trailing)
    }
}

/// Clip-editing keys handled in the arranger (outside text fields).
private enum EditCommand {
    case cut, copy, paste, selectAll, clearSelection
    /// ⌘T, ⌘D, ⌘J, ⌘M: the clip commands of the right-click menus.
    case split, duplicate, merge, toggleMute
    /// ⌫ / ⌦: the selected clips or range (notes in the piano roll).
    case delete
}

private struct SpacebarHandler: NSViewRepresentable {
    let action: () -> Void
    let rewind: () -> Void
    let record: () -> Void
    let undo: () -> Void
    let redo: () -> Void
    let edit: (EditCommand) -> Void

    init(
        action: @escaping () -> Void,
        rewind: @escaping () -> Void,
        record: @escaping () -> Void,
        undo: @escaping () -> Void,
        redo: @escaping () -> Void,
        edit: @escaping (EditCommand) -> Void
    ) {
        self.action = action
        self.rewind = rewind
        self.record = record
        self.undo = undo
        self.redo = redo
        self.edit = edit
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(action: action, rewind: rewind, record: record, undo: undo, redo: redo, edit: edit)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.view = view
        context.coordinator.startMonitoring()
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.action = action
        context.coordinator.rewind = rewind
        context.coordinator.record = record
        context.coordinator.undo = undo
        context.coordinator.redo = redo
        context.coordinator.edit = edit
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stopMonitoring()
    }

    final class Coordinator {
        var action: () -> Void
        var rewind: () -> Void
        var record: () -> Void
        var undo: () -> Void
        var redo: () -> Void
        var edit: (EditCommand) -> Void
        weak var view: NSView?
        private var monitor: Any?
        private var mouseMonitor: Any?

        init(
            action: @escaping () -> Void,
            rewind: @escaping () -> Void,
            record: @escaping () -> Void,
            undo: @escaping () -> Void,
            redo: @escaping () -> Void,
            edit: @escaping (EditCommand) -> Void
        ) {
            self.action = action
            self.rewind = rewind
            self.record = record
            self.undo = undo
            self.redo = redo
            self.edit = edit
        }

        func startMonitoring() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                // An edit is waiting for stretched recordings: only the
                // progress window's keys and ⌘Q work. The menu does not get
                // ⌘Q while that window is up; the quit itself waits.
                if ClipStretcher.isRunning {
                    guard event.modifierFlags.contains(.command) else { return event }
                    if event.characters(byApplyingModifiers: .command)?.lowercased() == "q" { NSApp.terminate(nil) }
                    return nil
                }
                let modifiers = event.modifierFlags
                let hasCommand = modifiers.contains(.command)
                let hasShift = modifiers.contains(.shift)
                let hasOtherModifier = modifiers.intersection([.control, .option]).isEmpty == false

                if Self.isEditingText(in: event.window) {
                    return event
                }

                if hasCommand && !hasOtherModifier {
                    if event.keyCode == 6 {
                        if hasShift {
                            self.redo()
                        } else {
                            self.undo()
                        }
                        return nil
                    }
                    if event.keyCode == 16 {
                        self.redo()
                        return nil
                    }
                    let editCommands: [UInt16: EditCommand] = [
                        7: .cut, 8: .copy, 9: .paste, 0: .selectAll
                    ]
                    if !hasShift, let command = editCommands[event.keyCode] {
                        // Text the user selected (a chat message: selectable,
                        // not editable) keeps ⌘C / ⌘A; ⌘V there goes to the
                        // chat's input. The chat window never edits clips.
                        if Self.hasTextSelectionFocus(in: event.window) || Self.isChatWindow(event.window) {
                            if command == .paste {
                                ChatCenter.shared.focus.focusInput(in: event.window)
                            }
                            return event
                        }
                        self.edit(command)
                        return nil
                    }
                    // Clip commands only in the main window, so a plug-in
                    // window keeps these keys.
                    let clipCommands: [UInt16: EditCommand] = [
                        17: .split, 2: .duplicate, 38: .merge, 46: .toggleMute
                    ]
                    if !hasShift, event.window === self.view?.window,
                       let command = clipCommands[event.keyCode] {
                        // ⌘M mutes; holding it must not toggle back and forth.
                        if !(command == .toggleMute && event.isARepeat) {
                            self.edit(command)
                        }
                        return nil
                    }
                    // ⌘M in another window (a plug-in's) still minimizes it:
                    // the Window menu's Minimize has no key in MyDAW.
                    if !hasShift, event.keyCode == 46, let window = event.window {
                        window.performMiniaturize(nil)
                        return nil
                    }
                }

                guard modifiers.intersection([.command, .control, .option, .shift]).isEmpty else {
                    return event
                }
                if EditorArrowKeys.handle(event) { return nil }
                switch event.keyCode {
                case 49 where event.window?.identifier == AudioEngineManager.pluginWindowIdentifier:
                    // The main window's play button takes Space through its
                    // keyboard shortcut, which only works while that window
                    // is key. A plug-in window starts and stops the transport
                    // here instead.
                    if !event.isARepeat {
                        self.action()
                    }
                    return nil
                case 51 where event.window === self.view?.window, 117 where event.window === self.view?.window:
                    // ⌫ / ⌦ in the main window. The arranger takes no keyboard
                    // focus, so SwiftUI's onDeleteCommand never reached it.
                    self.edit(.delete)
                    return nil
                case 123 where (event.window?.firstResponder as? PianoRollCanvas)?.takesArrowKeys == true:
                    // Moves the notes selected in the piano roll.
                    return event
                case 123:
                    self.rewind()
                    return nil
                case 15:
                    // R: start recording (or stop, like the record button).
                    // Holding the key must not toggle again.
                    if !event.isARepeat {
                        self.record()
                    }
                    return nil
                case 53:
                    // Pass Escape on so dialogs can still use it to cancel.
                    self.edit(.clearSelection)
                    return event
                default:
                    return event
                }
            }
            mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                if let window = event.window,
                   window === self?.view?.window || window.identifier == AudioEngineManager.pluginWindowIdentifier {
                    FirstMouse.enable(for: event, in: window)
                }
                guard let window = event.window,
                      let firstResponder = window.firstResponder as? NSView,
                                            let contentView = window.contentView else {
                                        return event
                                }
                                let contentPoint = contentView.convert(event.locationInWindow, from: nil)
                                guard let hitView = contentView.hitTest(contentPoint),
                      hitView !== firstResponder,
                      !hitView.isDescendant(of: firstResponder) else {
                    return event
                }
                window.makeFirstResponder(nil)
                return event
            }
        }

        /// Typing goes to a text field being edited, not to the shortcuts.
        /// Selectable text has the keyboard (editable or not): a chat
        /// message's selection is a non-editable field editor.
        private static func hasTextSelectionFocus(in window: NSWindow?) -> Bool {
            switch window?.firstResponder {
            case let textView as NSTextView:
                return textView.isEditable || textView.isSelectable
            case let textField as NSTextField:
                return textField.isEditable || textField.isSelectable
            default:
                return false
            }
        }

        private static func isChatWindow(_ window: NSWindow?) -> Bool {
            guard let window else { return false }
            return window.frameAutosaveName == ChatWindowController.autosaveName
        }

        private static func isEditingText(in window: NSWindow?) -> Bool {
            switch window?.firstResponder {
            case let textView as NSTextView:
                return textView.isEditable
            case let textField as NSTextField:
                return textField.isEditable
            default:
                return false
            }
        }

        func stopMonitoring() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            if let mouseMonitor {
                NSEvent.removeMonitor(mouseMonitor)
                self.mouseMonitor = nil
            }
        }
    }
}

/// A click on a window that is not key (or while MyDAW is in the background)
/// only brings the window forward unless the clicked view accepts the first
/// mouse. SwiftUI's hosting views and most plug-in views decline it, so a
/// fader or button needed a second click. The clicked view's class is made to
/// accept it before AppKit dispatches the click, so the first click acts.
private enum FirstMouse {
    private static var enabledClasses = Set<ObjectIdentifier>()

    static func enable(for event: NSEvent, in window: NSWindow) {
        guard !window.isKeyWindow || !NSApp.isActive,
              let contentView = window.contentView,
              let frameView = contentView.superview,
              let hitView = frameView.hitTest(event.locationInWindow),
              hitView.isDescendant(of: contentView),
              !hitView.acceptsFirstMouse(for: event),
              let viewClass = object_getClass(hitView),
              enabledClasses.insert(ObjectIdentifier(viewClass)).inserted else { return }
        let selector = #selector(NSView.acceptsFirstMouse(for:))
        guard let method = class_getInstanceMethod(viewClass, selector) else { return }
        let acceptsFirstMouse: @convention(block) (NSView, NSEvent?) -> Bool = { _, _ in true }
        class_replaceMethod(
            viewClass,
            selector,
            imp_implementationWithBlock(acceptsFirstMouse),
            method_getTypeEncoding(method)
        )
    }
}
