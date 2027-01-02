import SwiftUI
import UniformTypeIdentifiers

public struct WaveformLaneView: View {
    /// Zoom and track height: observed so this view follows them (see
    /// `ProjectState.timelineGeometry`).
    @EnvironmentObject var timelineGeometry: TimelineGeometry
    /// Clips outside it are not built: they are off screen, and building
    /// hundreds of clip views on every zoom step was a large part of its cost.
    @EnvironmentObject var waveformDrawWindow: DrawWindowState
    @ObservedObject public var track: AudioTrack
    @ObservedObject public var projectState: ProjectState
    public let timelineWidth: CGFloat

    public init(track: AudioTrack, projectState: ProjectState, timelineWidth: CGFloat) {
        self.track = track
        self.projectState = projectState
        self.timelineWidth = timelineWidth
    }

    /// The take being recorded (see `AudioClipView`), which grows with the
    /// playhead.
    private func isLiveRecordingClip(_ clip: AudioClip) -> Bool {
        // Asked of the engine, not the R button, so the take stays live
        // whatever the button shows.
        projectState.audioEngine.isRecordingTake(clip.id)
    }

    /// Whether its start and end can be dragged, also where they lie under
    /// another clip.
    func isTrimmable(_ clip: AudioClip) -> Bool {
        !clip.isFileMissing && !isLiveRecordingClip(clip)
            && projectState.silencePreview?.clipIDs.contains(clip.id) != true
    }

    public var body: some View {
        let rowHeight = TrackHeaderView.rowHeight(for: track, scale: projectState.trackHeightScale)
        ZStack(alignment: .leading) {
            // Background lane, tinted red while the track is armed.
            Rectangle()
                // Not a track in take mode: its armed take is.
                .fill(track.isRecordArmed && !track.hasTakes
                    ? Color(red: 0.20, green: 0.09, blue: 0.10)
                    : Color(red: 0.10, green: 0.11, blue: 0.13))
                .frame(width: timelineWidth, height: rowHeight)

            // Grid Lines (every second or every 5 seconds depending on zoom),
            // only across the draw window: the lane spans the whole song, and
            // drawing all of it again on every zoom step was wasted.
            let gridWindow = waveformDrawWindow.range
            Canvas { context, size in
                let pps = projectState.pixelsPerSecond
                let stepSeconds: Double = pps > 60 ? 1.0 : 5.0
                let stepPixels = stepSeconds * Double(pps)
                let firstStep = max(0.0, (gridWindow.lowerBound / stepSeconds).rounded(.down))
                let endX = min(Double(size.width), gridWindow.upperBound * Double(pps))

                var lines = Path()
                var x = firstStep * stepPixels
                while x < endX {
                    lines.move(to: CGPoint(x: x, y: 0))
                    lines.addLine(to: CGPoint(x: x, y: size.height))
                    x += stepPixels
                }
                context.stroke(lines, with: .color(Color.white.opacity(0.04)), lineWidth: 1)
            }
            .frame(width: timelineWidth, height: rowHeight)

            // Each recording session is displayed as a separate timeline clip.
            if !track.clips.isEmpty {
                // Worked out once for the lane, not once per clip.
                let laneClips = projectState.layeringClips(for: track)
                let layerSpans = ClipLayering.spans(for: laneClips)
                let layerNumbers = ClipLayering.layerNumbers(layerSpans)
                let window = waveformDrawWindow.range
                let builtClips = track.clips.filter { clip in
                    (clip.startTime <= window.upperBound && clip.startTime + clip.duration >= window.lowerBound)
                        || track.selectedClipIDs.contains(clip.id) || isLiveRecordingClip(clip)
                }
                ZStack(alignment: .leading) {
                    ForEach(builtClips) { clip in
                        if isLiveRecordingClip(clip) {
                            LiveRecordingClipView(
                                clock: projectState.audioEngine.transportClock,
                                clip: clip,
                                track: track,
                                projectState: projectState,
                                height: rowHeight - 4,
                                layerSpans: layerSpans
                            )
                        } else if let preview = projectState.silencePreview, preview.clipIDs.contains(clip.id) {
                            SilencePreviewClipView(
                                preview: preview, clip: clip, track: track, projectState: projectState, height: rowHeight - 4)
                        } else {
                            AudioClipView(
                                clip: clip,
                                track: track,
                                projectState: projectState,
                                height: rowHeight - 4,
                                layerSpans: layerSpans,
                                layerNumber: layerNumbers[clip.id],
                                crossfades: CrossfadeLayer.layers(under: clip, clips: laneClips, spans: layerSpans),
                                clipsBelow: builtClips.prefix { $0 !== clip }.filter(isTrimmable)
                            )
                        }
                    }
                }
                .frame(width: timelineWidth, height: rowHeight, alignment: .leading)
            } else if !track.midiClips.isEmpty {
                let layerNumbers = ClipLayering.layerNumbers(ClipLayering.spans(for: track.midiClips))
                ZStack(alignment: .topLeading) {
                    ForEach(track.midiClips) { clip in
                        MIDIClipView(clip: clip, track: track, projectState: projectState, height: max(1, rowHeight - 4),
                                     layerNumber: layerNumbers[clip.id],
                                     clipsBelow: Array(track.midiClips.prefix { $0 !== clip }))
                    }
                }
                .frame(width: timelineWidth, height: rowHeight, alignment: .topLeading)
            } else if track.kind == .audio && !track.hasTakes || track.kind == .instrument
                        || track.kind == .take && track.isRecordArmed {
                // Empty lane placeholder
                HStack {
                    Spacer()
                    if track.isAudioRecordArmed || track.kind == .take {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(Color.red)
                                .frame(width: 8, height: 8)
                            Text("Ready to Record: Press Start / Spacebar")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(.red.opacity(0.8))
                        }
                    } else {
                        Text("No Audio Recorded - Click [R] to Arm for Recording")
                            .font(.system(size: 11, weight: .regular))
                            .foregroundColor(.white.opacity(0.25))
                    }
                    Spacer()
                }
                .frame(width: timelineWidth, height: rowHeight)
            }

            if track.kind == .take {
                TakeRangeArea(take: track, projectState: projectState)
                    .frame(width: timelineWidth, height: rowHeight / 2.0)
                    .offset(y: rowHeight / 4.0)
            }

            if track.isVolumeAutomationEnabled {
                VolumeAutomationOverlay(
                    owner: track,
                    selection: projectState.automationSelection,
                    projectState: projectState,
                    timelineWidth: timelineWidth,
                    rowHeight: rowHeight
                )
            }
        }
        .frame(width: timelineWidth, height: rowHeight)
        // Clips have their own gestures; these fire only on empty lane space.
        .contentShape(Rectangle())
        .modifier(TakeLaneCursor(isTake: track.kind == .take, rowHeight: rowHeight))
        .gesture(timeSelectionGesture)
        // Double-click on empty space of an instrument lane: a new MIDI clip.
        // Only there: next to a double tap, a single tap waits for the
        // double-click interval, and audio lanes need not wait.
        .gesture(
            SpatialTapGesture(count: 2).onEnded { value in
                projectState.clearSelection()
                if midiClip(atX: value.location.x) == nil {
                    projectState.createMIDIClip(trackId: track.id, atTime: Double(value.location.x / projectState.pixelsPerSecond))
                }
            },
            including: track.kind == .instrument ? .all : .subviews
        )
        .onTapGesture {
            projectState.clearSelection()
            projectState.automationSelection.setMasterTarget(false)
        }
        // Right-click menus are built in AppKit at the click, after the
        // clicked clip is selected (a SwiftUI menu is built beforehand).
        .background(LaneMenuMonitor(
            menu: { x in laneMenu(atX: x) },
            pointMenu: { location in
                VolumeAutomationMenu.menu(at: location, owner: track, projectState: projectState, rowHeight: rowHeight)
            },
            press: { location, modifiers in releaseTimeSelection(at: location, modifiers: modifiers, rowHeight: rowHeight) }
        ))
        .coordinateSpace(name: "timeline")
        .overlay(
            Rectangle()
                .stroke(Color.white.opacity(0.06), lineWidth: 0.5)
        )
        .onDrop(of: [UTType.fileURL], isTargeted: nil) { providers in
            guard let provider = providers.first else { return false }
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url: URL?
                if let itemURL = item as? URL {
                    url = itemURL
                } else if let itemURL = item as? NSURL {
                    url = itemURL as URL
                } else if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else {
                    url = nil
                }

                guard let url else { return }
                Task { @MainActor in
                    if ["mid", "midi", "smf"].contains(url.pathExtension.lowercased()) {
                        projectState.importMIDIFile(url, intoTrackId: track.id)
                    } else {
                        projectState.importAudioFile(url, intoTrackId: track.id)
                    }
                }
            }
            return true
        }
    }

    /// Dragging across empty lane space selects the clips it touches
    /// (Shift adds to the selection); Cmd-drag selects a time range instead.
    private var timeSelectionGesture: some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .named("timelineScroll"))
            .onChanged { value in
                let pps = projectState.pixelsPerSecond
                if projectState.timeSelectionAnchor == nil && projectState.marqueeRect == nil {
                    let modifiers = NSEvent.modifierFlags
                    if modifiers.contains(.command) {
                        projectState.beginTimeSelection(
                            atTime: Double(value.startLocation.x / pps),
                            timelineY: value.startLocation.y
                        )
                    } else {
                        projectState.beginMarquee(
                            at: value.startLocation,
                            additive: modifiers.contains(.shift)
                        )
                    }
                }
                if projectState.marqueeRect != nil {
                    projectState.updateMarquee(from: value.startLocation, to: value.location)
                } else {
                    projectState.updateTimeSelection(
                        toTime: Double(value.location.x / pps),
                        timelineY: value.location.y
                    )
                }
            }
            .onEnded { _ in
                projectState.endMarquee()
                projectState.endTimeSelection()
            }
    }

    /// ⇧-click in the time range lets go of it, the selected dots staying; on
    /// a dot, ⇧ means the dot. True when the press was used for this.
    private func releaseTimeSelection(
        at location: CGPoint, modifiers: NSEvent.ModifierFlags, rowHeight: CGFloat
    ) -> Bool {
        guard modifiers.intersection([.shift, .command, .option, .control]) == .shift,
              projectState.isInTimeSelection(
                  trackID: track.id, time: Double(location.x / projectState.pixelsPerSecond)),
              !VolumeAutomationMenu.isOnPoint(
                  at: location, owner: track, projectState: projectState, rowHeight: rowHeight)
        else { return false }
        projectState.timeSelection = nil
        return true
    }

    /// Menu for a right-click at `x` in this lane: the range menu inside the
    /// time selection; on a clip, the clip menu (the clip is selected first
    /// unless it is already selected); elsewhere the clipboard menu.
    private func laneMenu(atX x: CGFloat) -> NSMenu {
        let time = Double(x / projectState.pixelsPerSecond)
        if projectState.isInTimeSelection(trackID: track.id, time: time) {
            return LaneMenu.editMenu(projectState, take: track.kind == .take ? track : nil)
        }
        if let clip = clip(atX: x) {
            projectState.selectForMenu(trackId: track.id, clipId: clip.id)
            return LaneMenu.clipMenu(projectState, track: track, clip: clip)
        }
        if let clip = midiClip(atX: x) {
            return LaneMenu.midiClipMenu(projectState, track: track, clip: clip)
        }
        return LaneMenu.editMenu(projectState)
    }

    /// The topmost MIDI clip drawn at `x`.
    private func midiClip(atX x: CGFloat) -> MIDIClip? {
        let map = projectState.tempoMap
        let pps = projectState.pixelsPerSecond
        return track.midiClips.last { clip in
            let start = CGFloat(map.seconds(atTick: clip.startTick)) * pps
            return x >= start && x <= max(start + 4.0, CGFloat(map.seconds(atTick: clip.endTick)) * pps)
        }
    }

    /// The topmost clip drawn at `x` (later clips lie on top).
    private func clip(atX x: CGFloat) -> AudioClip? {
        let pps = projectState.pixelsPerSecond
        return track.clips.last { clip in
            let start = CGFloat(clip.startTime) * pps
            return x >= start && x <= start + max(4.0, CGFloat(clip.duration) * pps)
        }
    }
}

/// The lane right-click menus.
@MainActor
private enum LaneMenu {
    /// Clipboard commands, plus the range commands when a range is selected.
    /// In a take's range, copying it to the track comes first.
    static func editMenu(_ projectState: ProjectState, take: AudioTrack? = nil) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        if let take {
            menu.addItem(ClosureMenuItem(String(localized: "Copy to Track"), symbol: "arrow.up",
                                         enabled: projectState.canCopyToTrack(from: take)) {
                projectState.copySelectedRangeToTrack(from: take)
            })
            menu.addItem(.separator())
        }
        addEditItems(to: menu, projectState)
        menu.addItem(.separator())
        menu.addItem(fadeShapeItem(projectState))
        return menu
    }

    private static func addEditItems(to menu: NSMenu, _ projectState: ProjectState) {
        let isRecording = projectState.audioEngine.isRecording
        menu.addItem(ClosureMenuItem(String(localized: "Cut"), symbol: "scissors",
                                     enabled: !isRecording && projectState.canCopy, shortcut: .cut) {
            projectState.cutSelection()
        })
        menu.addItem(ClosureMenuItem(String(localized: "Copy"), symbol: "doc.on.doc",
                                     enabled: projectState.canCopy, shortcut: .copy) {
            projectState.copySelection()
        })
        menu.addItem(ClosureMenuItem(String(localized: "Paste at Playhead"), symbol: "doc.on.clipboard",
                                     enabled: !isRecording && projectState.canPaste, shortcut: .paste) {
            projectState.paste()
        })
        guard projectState.timeSelection != nil else { return }
        // With a range selected, ⌫ and ⌘T act on the range.
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(String(localized: "Delete Range"), symbol: "delete.left",
                                     enabled: !isRecording, shortcut: .delete) {
            projectState.deleteTimeSelection()
        })
        menu.addItem(ClosureMenuItem(String(localized: "Crop to Range"), symbol: "crop",
                                     enabled: !isRecording) {
            projectState.cropToTimeSelection()
        })
        menu.addItem(ClosureMenuItem(String(localized: "Split at Range Edges"), symbol: "square.split.2x1",
                                     enabled: !isRecording, shortcut: .split) {
            projectState.splitAtTimeSelection()
        })
        menu.addItem(.separator())
        let canUseRange = !projectState.audioEngine.isRecordPass
        menu.addItem(ClosureMenuItem(String(localized: "Repeat This Range"), symbol: "repeat", enabled: canUseRange) {
            projectState.useTimeSelection(repeating: true)
        })
        menu.addItem(ClosureMenuItem(String(localized: "Punch This Range"), symbol: "record.circle", enabled: canUseRange) {
            projectState.useTimeSelection(repeating: false)
        })
    }

    /// The fade shapes to choose from, in the order of the dialog's pop-ups.
    private static let fadeShapes: [(name: String, curve: FadeCurve)] = [
        (String(localized: "Auto"), .auto),
        (String(localized: "Linear"), .linear),
        (String(localized: "Equal Power"), .equalPower),
        (String(localized: "Gentle"), .bend(midpoint: 0.2)),
        (String(localized: "Steep"), .bend(midpoint: 0.8)),
    ]

    /// The fades clips get by themselves. A clip's own fades are set with its
    /// handles.
    private static func fadeShapeItem(_ projectState: ProjectState) -> NSMenuItem {
        ClosureMenuItem(String(localized: "Fade Shape Settings…"), symbol: "slider.horizontal.3",
                        enabled: !projectState.audioEngine.isRecording) {
            if let fades = askForFades(projectState.fadeSettings) {
                projectState.fadeSettings = fades
            }
        }
    }

    /// A dialog with length and shape of both fades; nil when cancelled.
    private static func askForFades(_ fades: ClipFadeSettings) -> ClipFadeSettings? {
        let alert = NSAlert()
        alert.messageText = String(localized: "Fade Shape Settings")
        alert.informativeText = String(localized: "Length and shape of the fades that are added automatically when a clip is moved onto another clip. Clips that already have a fade are not changed. 0 ms: no fade is added.")
        alert.addButton(withTitle: String(localized: "OK"))
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"

        // Placed by hand: in a stack view the fields collapsed to nothing.
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 330, height: 60))
        func addRow(_ name: String, y: CGFloat, _ duration: Double, _ curve: FadeCurve)
            -> (length: () -> Double?, curve: () -> FadeCurve, field: NSTextField) {
            let label = NSTextField(labelWithString: name)
            label.frame = NSRect(x: 0, y: y + 3, width: 92, height: 17)
            let text = String(format: "%g", (duration * 10_000.0).rounded() / 10.0)
            let field = NSTextField(frame: NSRect(x: 96, y: y, width: 60, height: 22))
            field.stringValue = text
            field.alignment = .right
            let unit = NSTextField(labelWithString: "ms")
            unit.frame = NSRect(x: 160, y: y + 3, width: 26, height: 17)
            let popup = NSPopUpButton(frame: NSRect(x: 190, y: y - 2, width: 140, height: 26), pullsDown: false)
            popup.addItems(withTitles: fadeShapes.map(\.name))
            popup.selectItem(at: fadeShapes.firstIndex { $0.curve == curve } ?? 0)
            for part in [label, field, unit, popup] { view.addSubview(part) }
            let length: () -> Double? = {
                // Left as it was: not rounded to what the field shows.
                if field.stringValue == text { return duration }
                let typed = (field.stringValue.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? field.stringValue)
                    .trimmingCharacters(in: .whitespaces)
                guard let ms = Double(typed), ms >= 0, ms <= ClipFadeSettings.maximumDuration * 1000.0 else { return nil }
                return ms / 1000.0
            }
            return (length, { fadeShapes[max(0, popup.indexOfSelectedItem)].curve }, field)
        }
        let fadeIn = addRow(String(localized: "Fade In"), y: 34, fades.inDuration, fades.inCurve)
        let fadeOut = addRow(String(localized: "Fade Out"), y: 2, fades.outDuration, fades.outCurve)
        fadeIn.field.nextKeyView = fadeOut.field
        fadeOut.field.nextKeyView = fadeIn.field
        alert.accessoryView = view

        while true {
            // Once the alert is up, the cursor goes into the first field. Not
            // through the main queue: the menu's action holds it until the
            // alert is closed.
            RunLoop.main.perform(inModes: [.modalPanel]) {
                MainActor.assumeIsolated { _ = alert.window.makeFirstResponder(fadeIn.field) }
            }
            guard alert.runModal() == .alertFirstButtonReturn else { return nil }
            if let inDuration = fadeIn.length(), let outDuration = fadeOut.length() {
                return ClipFadeSettings(inDuration: inDuration, outDuration: outDuration,
                                        inCurve: fadeIn.curve(), outCurve: fadeOut.curve())
            }
            let error = NSAlert()
            error.messageText = String(localized: "Enter a time from 0 to 10000 ms.")
            error.runModal()
        }
    }

    /// The key of a clip command, unless a range is selected: then the same
    /// key acts on the range (shown on the range items instead).
    private static func clipShortcut(_ shortcut: MenuShortcut, _ projectState: ProjectState) -> MenuShortcut? {
        projectState.timeSelection == nil ? shortcut : nil
    }

    /// "Guitar_001.wav, mono 24bit 44.1kHz 7.8MB": the name, then the format
    /// and size when the file can be read.
    private static func fileDescription(_ url: URL) -> String {
        guard let info = try? ClipAudioProcessing.fileInfo(url) else { return url.lastPathComponent }
        let channels: String
        switch info.channelCount {
        case 1: channels = "mono"
        case 2: channels = "stereo"
        default: channels = "\(info.channelCount)ch"
        }
        let bits = info.isFloat ? "\(info.bitDepth)bit float" : "\(info.bitDepth)bit"
        // 44100 → "44.1kHz", 48000 → "48kHz".
        let rate = String(format: "%gkHz", (info.sampleRate / 100.0).rounded() / 10.0)
        var parts = [channels, bits, rate]
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
            let formatter = ByteCountFormatter()
            formatter.countStyle = .file
            parts.append(String(formatter.string(fromByteCount: Int64(size)).filter { !$0.isWhitespace }))
        }
        return "\(url.lastPathComponent), \(parts.joined(separator: " "))"
    }

    /// The "Bring Hidden Clip to Top" submenu ("[2] Guitar_001.wav  (5:1:0)"),
    /// when clips are hidden. The number is the one drawn on the clip.
    private static func addHiddenClipItems(
        to menu: NSMenu, _ hidden: [(id: UUID, name: String, ticks: Double)], numbers: [UUID: Int],
        symbol: String, _ projectState: ProjectState, bringToTop: @escaping @MainActor (UUID) -> Void
    ) {
        guard !hidden.isEmpty else { return }
        let isRecording = projectState.audioEngine.isRecording
        let item = NSMenuItem(title: String(localized: "Bring Hidden Clip to Top"), action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: "square.3.layers.3d.bottom.filled", accessibilityDescription: nil)
        item.isEnabled = !isRecording
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        for clip in hidden {
            let number = numbers[clip.id].map { "[\($0)] " } ?? ""
            // The position tells pieces of one file apart.
            let position = ControlUnits.bbtText(ticks: clip.ticks, in: projectState)
            submenu.addItem(ClosureMenuItem(
                "\(number)\(clip.name)  (\(position))", symbol: symbol, enabled: !isRecording
            ) {
                bringToTop(clip.id)
            })
        }
        item.submenu = submenu
        menu.addItem(item)
    }

    /// Commands on the clicked MIDI clip, or on every selected MIDI clip
    /// when the clicked one is part of the selection (selected first when
    /// it is not), then the clipboard commands.
    static func midiClipMenu(_ projectState: ProjectState, track: AudioTrack, clip: MIDIClip) -> NSMenu {
        if !track.selectedMIDIClipIDs.contains(clip.id) {
            projectState.selectMIDIClip(trackId: track.id, clipId: clip.id)
        }
        let isRecording = projectState.audioEngine.isRecording
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(ClosureMenuItem(
            String(localized: clip.isMuted ? "Unmute Clip" : "Mute Clip"),
            symbol: clip.isMuted ? "speaker.wave.2" : "speaker.slash",
            enabled: !isRecording,
            shortcut: .mute
        ) {
            projectState.toggleMuteMIDIClips(trackId: track.id, clipId: clip.id)
        })
        menu.addItem(ClosureMenuItem(String(localized: "Duplicate Clip"), symbol: "plus.square.on.square",
                                     enabled: !isRecording, shortcut: .duplicate) {
            projectState.duplicateMIDIClips(trackId: track.id, clipId: clip.id)
        })
        menu.addItem(ClosureMenuItem(String(localized: "Split at Cursor"), symbol: "scissors",
                                     enabled: projectState.canChangeInstrument,
                                     shortcut: clipShortcut(.split, projectState)) {
            projectState.splitMIDIClips(trackId: track.id, clipId: clip.id)
        })
        menu.addItem(ClosureMenuItem(String(localized: "Merge Clips"), symbol: "rectangle.compress.vertical",
                                     enabled: !isRecording && projectState.canMergeMIDIClips, shortcut: .merge) {
            projectState.mergeSelectedMIDIClips()
        })
        menu.addItem(ClosureMenuItem(String(localized: "Apply Sustain to Notes…"), symbol: "pianokeys",
                                     enabled: !isRecording) {
            projectState.applySustainToNotes(trackId: track.id, clipId: clip.id)
        })
        menu.addItem(.separator())
        let count = projectState.selectedMIDIClips.count
        menu.addItem(ClosureMenuItem(
            count > 1 ? String(localized: "Bring These Clips to Top (\(count))") : String(localized: "Bring This Clip to Top"),
            symbol: "square.3.layers.3d.top.filled",
            enabled: !isRecording && projectState.canBringMIDIClipsToTop(clipId: clip.id)
        ) {
            projectState.bringMIDIClipsToTop(trackId: track.id, clipId: clip.id)
        })
        addHiddenClipItems(
            to: menu,
            projectState.hiddenMIDIClips(under: clip.id, on: track).map {
                (id: $0.id, name: String(localized: "MIDI Clip"), ticks: Double($0.startTick))
            },
            numbers: ClipLayering.layerNumbers(ClipLayering.spans(for: track.midiClips)),
            symbol: "pianokeys", projectState
        ) { hiddenID in
            projectState.bringHiddenMIDIClipToTop(trackId: track.id, clipId: hiddenID)
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(String(localized: "Delete Clip"), symbol: "trash",
                                     enabled: !isRecording, shortcut: clipShortcut(.delete, projectState)) {
            projectState.deleteMIDIClips(trackId: track.id, clipId: clip.id)
        })
        menu.addItem(.separator())
        addEditItems(to: menu, projectState)
        return menu
    }

    /// Commands on the clicked clip, or on every selected clip when the
    /// clicked one is part of the selection.
    static func clipMenu(_ projectState: ProjectState, track: AudioTrack, clip: AudioClip) -> NSMenu {
        let engine = projectState.audioEngine
        let isRecording = engine.isRecording
        let isBusy = engine.isPlaying || engine.isRecording
        let targets = projectState.menuTargets(trackId: track.id, clipId: clip.id)
        let count = targets.count
        let isMulti = count > 1
        // A lone clip whose file is missing only offers what can fix or drop it.
        let isMissingOnly = !isMulti && clip.isFileMissing
        let trackId = track.id
        let clipId = clip.id

        let menu = NSMenu()
        menu.autoenablesItems = false

        // The numbers shown on the clips.
        let numbers = ClipLayering.layerNumbers(ClipLayering.spans(for: track.clips))
        let number = numbers[clipId].map { "[\($0)] " } ?? ""
        if isMulti {
            menu.addItem(ClosureMenuItem(String(localized: "\(count) Clips"), symbol: "square.stack", enabled: false) {})
        } else if clip.isFileMissing {
            menu.addItem(ClosureMenuItem(number + clip.fileURL.lastPathComponent, symbol: "doc", enabled: false) {})
        } else {
            let fileURL = clip.recordingURL
            let item = ClosureMenuItem(number + fileDescription(fileURL), symbol: "doc", enabled: true) {
                NSWorkspace.shared.activateFileViewerSelecting([fileURL])
            }
            item.toolTip = String(localized: "Show in Finder")
            menu.addItem(item)
        }

        if !isMissingOnly {
            menu.addItem(.separator())
            addEditItems(to: menu, projectState)
            menu.addItem(.separator())
            menu.addItem(ClosureMenuItem(
                isMulti ? String(localized: "Normalize (\(count))") : String(localized: "Normalize"),
                symbol: "waveform.badge.plus", enabled: !isRecording
            ) {
                projectState.normalizeClips(trackId: trackId, clipId: clipId)
            })
            menu.addItem(ClosureMenuItem(
                isMulti ? String(localized: "Reverse (\(count))") : String(localized: "Reverse"),
                symbol: "arrow.uturn.backward", enabled: !isRecording
            ) {
                projectState.reverseClips(trackId: trackId, clipId: clipId)
            })
            menu.addItem(ClosureMenuItem(
                isMulti ? String(localized: "Strip Silence… (\(count))") : String(localized: "Strip Silence…"),
                symbol: "waveform.path.badge.minus",
                enabled: !isRecording && targets.contains { !$0.clip.waveformCache.fineChannelPeaks.isEmpty }
            ) {
                projectState.showStripSilence(trackId: trackId, clipId: clipId)
            })
            let changesPitch = targets.contains { $0.clip.tempo?.pitch != nil }
            let pitch = ClosureMenuItem(
                isMulti ? String(localized: "Change Pitch… (\(count))") : String(localized: "Change Pitch…"),
                symbol: "tuningfork",
                enabled: projectState.canChangeClipPitch && targets.contains { !$0.clip.isFileMissing }
            ) {
                projectState.showClipPitch(trackId: trackId, clipId: clipId)
            }
            pitch.state = changesPitch ? .on : .off
            menu.addItem(pitch)
            addARAItem(to: menu, targets: targets.map(\.clip), trackId: trackId, clipId: clipId, projectState)
            let follow = ClosureMenuItem(
                isMulti ? String(localized: "Stretch to Follow the Tempo (\(count))") : String(localized: "Stretch to Follow the Tempo"),
                symbol: "metronome", enabled: projectState.canEditTempoMap
            ) {
                projectState.toggleFollowTempo(trackId: trackId, clipId: clipId)
            }
            follow.toolTip = String(localized: "Stretches the clip to the song's tempo without changing its pitch. The recording itself is not changed, and is played as it is where the tempo is the one it was recorded at.")
            let following = targets.filter { $0.clip.followsTempo }.count
            follow.state = following == 0 ? .off : (following == count ? .on : .mixed)
            menu.addItem(follow)
        }

        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(String(localized: "Choose Recording File…"), symbol: "folder",
                                     enabled: !isMulti && !isBusy) {
            projectState.locateClipFile(trackId: trackId, clipId: clipId)
        })

        menu.addItem(.separator())
        let willMute = targets.contains { !$0.clip.isMuted }
        let muteTitle: String
        switch (willMute, isMulti) {
        case (true, false): muteTitle = String(localized: "Mute Recording")
        case (false, false): muteTitle = String(localized: "Unmute Recording")
        case (true, true): muteTitle = String(localized: "Mute Recordings (\(count))")
        case (false, true): muteTitle = String(localized: "Unmute Recordings (\(count))")
        }
        menu.addItem(ClosureMenuItem(muteTitle, symbol: willMute ? "speaker.slash.fill" : "speaker.wave.2.fill",
                                     enabled: !isRecording, shortcut: .mute) {
            projectState.toggleMuteMenuTargets(trackId: trackId, clipId: clipId)
        })

        menu.addItem(.separator())
        if !isMissingOnly {
            menu.addItem(fadeShapeItem(projectState))
            menu.addItem(.separator())
            menu.addItem(ClosureMenuItem(
                isMulti ? String(localized: "Duplicate Recordings (\(count))") : String(localized: "Duplicate Recording"),
                symbol: "plus.square.on.square", enabled: !isRecording, shortcut: .duplicate
            ) {
                projectState.duplicateMenuTargets(trackId: trackId, clipId: clipId)
            })
            let splitCount = projectState.splittableMenuTargets(trackId: trackId, clipId: clipId).count
            menu.addItem(ClosureMenuItem(
                isMulti ? String(localized: "Split at Cursor (\(splitCount))") : String(localized: "Split at Cursor"),
                symbol: "scissors", enabled: splitCount > 0 && !isBusy,
                shortcut: clipShortcut(.split, projectState)
            ) {
                projectState.splitMenuTargets(trackId: trackId, clipId: clipId)
            })
            menu.addItem(.separator())
            menu.addItem(ClosureMenuItem(
                isMulti ? String(localized: "Bring These Clips to Top (\(count))") : String(localized: "Bring This Clip to Top"),
                symbol: "square.3.layers.3d.top.filled",
                enabled: !isRecording && projectState.canBringMenuTargetsToTop(trackId: trackId, clipId: clipId)
            ) {
                projectState.bringMenuTargetsToTop(trackId: trackId, clipId: clipId)
            })
            addHiddenClipItems(
                to: menu,
                projectState.hiddenClips(under: clipId, on: track).map {
                    (id: $0.id, name: $0.fileURL.lastPathComponent,
                     ticks: ControlUnits.ticks(seconds: $0.startTime, in: projectState))
                },
                numbers: numbers, symbol: "waveform", projectState
            ) { hiddenID in
                projectState.bringHiddenClipToTop(trackId: trackId, clipId: hiddenID)
            }
            menu.addItem(.separator())
        }
        menu.addItem(ClosureMenuItem(
            isMulti ? String(localized: "Delete Recordings (\(count))") : String(localized: "Delete Recording"),
            symbol: "trash", enabled: !isRecording, shortcut: clipShortcut(.delete, projectState)
        ) {
            projectState.deleteMenuTargets(trackId: trackId, clipId: clipId)
        })
        return menu
    }

    /// Only with an ARA plug-in MyDAW supports on this Mac, or to take back
    /// what one has changed.
    private static func addARAItem(to menu: NSMenu, targets: [AudioClip], trackId: UUID, clipId: UUID, _ projectState: ProjectState) {
        let plugins = ARAClipHost.isOn ? ARAPlugin.all.filter(\.isInstalled) : []
        let edits = targets.compactMap { $0.tempo?.ara?.plugin }
        guard !plugins.isEmpty || !edits.isEmpty else { return }
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        for plugin in plugins {
            // One clip has the edits of one plug-in.
            let item = ClosureMenuItem(plugin.name, symbol: "waveform.and.magnifyingglass",
                                       enabled: projectState.canEditWithARA && targets.count == 1
                                           && !targets[0].isFileMissing && edits.allSatisfy { $0 == plugin.id }) {
                projectState.editWithARA(plugin, trackId: trackId, clipId: clipId)
            }
            item.state = edits.contains(plugin.id) ? .on : .off
            submenu.addItem(item)
        }
        if !plugins.isEmpty { submenu.addItem(.separator()) }
        submenu.addItem(ClosureMenuItem(String(localized: "Remove the Edits"), symbol: "arrow.uturn.backward",
                                        enabled: projectState.canEditWithARA && !edits.isEmpty) {
            projectState.removeARAEdits(trackId: trackId, clipId: clipId)
        })
        let item = NSMenuItem(title: String(localized: "Edit with ARA"), action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: "waveform.and.magnifyingglass", accessibilityDescription: nil)
        item.submenu = submenu
        menu.addItem(item)
    }
}

/// Menu item that runs a closure. It runs after the menu has closed, so a
/// command may open a panel or an alert.
/// A MIDI clip in the arranger: click selects (Shift or Cmd adds), dragging
/// its upper half moves the selection on the beat grid (Option copies; up or
/// down moves it to other instrument tracks), dragging its lower half (or
/// Cmd-drag) selects a time range as on audio clips, the edges trim,
/// right-click has the commands.
private struct MIDIClipView: View {
    /// Zoom and track height: observed so this view follows them (see
    /// `ProjectState.timelineGeometry`). Without it the lane's rebuild on a
    /// zoom step skips this view (its inputs are unchanged), and the box
    /// moved only on a later update.
    @EnvironmentObject var timelineGeometry: TimelineGeometry
    @ObservedObject var clip: MIDIClip
    @ObservedObject var track: AudioTrack
    @ObservedObject var projectState: ProjectState
    let height: CGFloat
    /// Place in the track's layer order (1 = bottom).
    let layerNumber: Int?
    /// The clips under this one in the layer order.
    let clipsBelow: [MIDIClip]
    /// The edge of a clip below that is being dragged.
    @State private var coveredTrim: CoveredEdge.ID?
    @State private var dragStartTick: Int?
    @State private var dragTrackDelta = 0
    @State private var trimStartTick: Int?
    @State private var isRangeDragging = false
    /// The press became a range drag, so mouse-up does not select the clip.
    @State private var didRangeDrag = false
    /// The selection was already changed at mouse-down (or the piano roll
    /// opened), so mouse-up leaves it.
    @State private var handledOnPress = false
    /// When the last press began and whether the clip was selected then,
    /// to tell a double-click.
    @State private var lastPress: (time: TimeInterval, wasSelected: Bool)?

    private static let edgeWidth: CGFloat = 6

    private func x(ofTick tick: Int) -> CGFloat {
        CGFloat(projectState.tempoMap.seconds(atTick: tick)) * timelineGeometry.pixelsPerSecond
    }

    private var isSelected: Bool { track.selectedMIDIClipIDs.contains(clip.id) }
    private var canEdit: Bool { !projectState.audioEngine.isRecording }

    var body: some View {
        let width = max(2, x(ofTick: clip.endTick) - x(ofTick: clip.startTick))
        MIDIClipPreview(clip: clip, color: track.color, tempoMap: projectState.tempoMap, isSelected: isSelected)
            .frame(width: width, height: height)
            .overlay {
                VStack(spacing: 0) {
                    Color.clear
                        .contentShape(Rectangle())
                        .hoverCursor(.openHand)
                    Color.clear
                        .contentShape(Rectangle())
                        .hoverCursor(.iBeam)
                }
            }
            .overlay(alignment: .topLeading) {
                ClipLayerBadge(number: layerNumber, clipWidth: width)
                    .offset(x: 4, y: 3)
            }
            .overlay(alignment: .topLeading) {
                ForEach(coveredEdges(width: width)) { edge in
                    if let target = clipsBelow.first(where: { $0.id == edge.id.clipID }) {
                        edgeHandle(of: target, isStart: edge.id.isStart, width: edge.width)
                            .offset(x: edge.x)
                    }
                }
            }
            .overlay(alignment: .leading) { edgeHandle(of: clip, isStart: true) }
            .overlay(alignment: .trailing) { edgeHandle(of: clip, isStart: false) }
            .contentShape(Rectangle())
            .gesture(dragGesture)
            // Selected at mouse-down. Tap gestures waited: one for the
            // mouse-up, and a single tap next to a double tap also for the
            // double-click interval.
            .onPress(clickTolerance: 3, down: pressDown, up: pressUp)
            .offset(x: x(ofTick: clip.startTick), y: 2)
            // While dragged to another track the arranger draws it above
            // every lane (see ArrangerView.midiClipDragPreviews).
            .opacity(projectState.midiDragVerticalOffset != 0 && isSelected ? 0 : 1)
            .allowsHitTesting(canEdit)
    }

    /// Mouse-down: a press on an unselected clip selects it (Shift adds). Cmd
    /// waits for mouse-up, as Cmd-drag selects a time range instead.
    /// A double-click opens the piano roll only on a clip that was selected
    /// before it; on an unselected one the second click does nothing.
    private func pressDown() {
        didRangeDrag = false
        let now = ProcessInfo.processInfo.systemUptime
        if let last = lastPress, now - last.time <= NSEvent.doubleClickInterval {
            lastPress = nil
            handledOnPress = true
            if last.wasSelected && isSelected {
                projectState.selectMIDIClip(trackId: track.id, clipId: clip.id)
                projectState.openPianoRoll(trackId: track.id, clipId: clip.id)
            }
            return
        }
        lastPress = (now, isSelected)
        let modifiers = NSEvent.modifierFlags
        handledOnPress = !isSelected && !modifiers.contains(.command)
        if handledOnPress {
            projectState.selectMIDIClip(trackId: track.id, clipId: clip.id, toggle: modifiers.contains(.shift))
        }
    }

    /// Mouse-up without a drag on a clip that was already selected: it
    /// becomes the only selection (Shift or Cmd removes it), so a press on a
    /// selection can still drag the whole selection.
    private func pressUp(isClick: Bool) {
        defer { handledOnPress = false }
        guard isClick, !handledOnPress, !didRangeDrag else { return }
        selectOnClick()
    }

    private func selectOnClick() {
        projectState.selectMIDIClip(trackId: track.id, clipId: clip.id,
                                    toggle: !NSEvent.modifierFlags.isDisjoint(with: [.command, .shift]))
    }

    /// Whether `y` (in the timeline) is in the clip's lower half.
    private func isLowerHalf(_ y: CGFloat) -> Bool {
        y - projectState.trackTopY(for: track.id) - 2 > height / 2
    }

    private var dragGesture: some Gesture {
        // 1 point, so a range starts at once; moving the clip starts later.
        DragGesture(minimumDistance: 1, coordinateSpace: .named("timelineScroll"))
            .onChanged { value in
                let pps = projectState.pixelsPerSecond
                if dragStartTick == nil, !isRangeDragging {
                    let modifiers = NSEvent.modifierFlags
                    if modifiers.contains(.command) || isLowerHalf(value.startLocation.y) {
                        // With a key held a click adds to the selection, so it
                        // may shake a little.
                        guard modifiers.isDisjoint(with: [.command, .shift]) || !value.isClick else { return }
                        isRangeDragging = true
                        didRangeDrag = true
                        projectState.beginTimeSelection(
                            atTime: Double(value.startLocation.x / pps), timelineY: value.startLocation.y)
                    }
                }
                if isRangeDragging {
                    projectState.updateTimeSelection(
                        toTime: Double(value.location.x / pps), timelineY: value.location.y)
                    return
                }
                if dragStartTick == nil {
                    guard !value.isClick else { return }
                    if !isSelected {
                        projectState.selectMIDIClip(
                            trackId: track.id,
                            clipId: clip.id,
                            toggle: NSEvent.modifierFlags.contains(.shift)
                        )
                    }
                    projectState.beginMIDIClipDrag(copy: NSEvent.modifierFlags.contains(.option))
                    dragStartTick = clip.startTick
                    DragCursor.hold(.openHand) { NSEvent.pressedMouseButtons & 1 != 0 }
                }
                let startTick = dragStartTick ?? clip.startTick
                let startSeconds = projectState.tempoMap.seconds(atTick: startTick)
                let rawSeconds = startSeconds + Double(value.translation.width / projectState.pixelsPerSecond)
                // Shift keeps the time, as for audio clips.
                let isTimeKept = NSEvent.modifierFlags.contains(.shift)
                projectState.updateMIDIClipDrag(
                    deltaTicks: isTimeKept ? 0 : projectState.snappedTick(seconds: rawSeconds) - startTick)
                let pointerTrack = projectState.trackID(atTimelineY: value.location.y)
                dragTrackDelta = trackDelta(to: pointerTrack)
                // Off its own track the clip follows the pointer, also over
                // an audio track (where it cannot land, as for audio clips).
                projectState.midiDragVerticalOffset = pointerTrack == nil || pointerTrack == track.id
                    ? 0
                    : value.translation.height
            }
            .onEnded { value in
                if isRangeDragging {
                    isRangeDragging = false
                    projectState.endTimeSelection()
                    // Hardly moved: a click.
                    if value.isClick { selectOnClick() }
                    return
                }
                guard dragStartTick != nil else { return }
                let delta = dragTrackDelta
                dragStartTick = nil
                projectState.midiDragVerticalOffset = 0
                dragTrackDelta = 0
                projectState.endMIDIClipDrag(trackDelta: delta)
            }
    }

    /// Instrument tracks from this clip's track to `destination` (0 when it
    /// is not an instrument track).
    private func trackDelta(to destination: UUID?) -> Int {
        let lanes = projectState.visibleTracks.filter { $0.kind == .instrument }
        guard let destination,
              let from = lanes.firstIndex(where: { $0.id == track.id }),
              let to = lanes.firstIndex(where: { $0.id == destination }) else { return 0 }
        return to - from
    }

    /// The edges of the clips below that lie under this clip.
    private func coveredEdges(width: CGFloat) -> [CoveredEdge] {
        let origin = x(ofTick: clip.startTick)
        return clipsBelow.flatMap { below in
            let start = x(ofTick: below.startTick) - origin
            return CoveredEdge.edges(
                of: below.id, start: start, end: max(start + 2, x(ofTick: below.endTick) - origin),
                under: width, handleWidth: Self.edgeWidth, dragged: coveredTrim)
        }
    }

    /// The start or end of `target`: this clip, or one below whose edge lies
    /// under this clip.
    private func edgeHandle(of target: MIDIClip, isStart: Bool, width: CGFloat = edgeWidth) -> some View {
        Rectangle()
            .fill(Color.white.opacity(0.001))
            .frame(width: width)
            .hoverCursor(isStart ? .resizeRight : .resizeLeft)
            .background(TrimCursorTracker(cursor: isStart ? .resizeRight : .resizeLeft))
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .named("timelineScroll"))
                    .onChanged { value in
                        (isStart ? HandleCursor.resizeRight : .resizeLeft).nsCursor.set()
                        if trimStartTick == nil {
                            if target !== clip {
                                coveredTrim = CoveredEdge.ID(clipID: target.id, isStart: isStart)
                                // Not a click on this clip at mouse-up.
                                didRangeDrag = true
                                DragCursor.hold((isStart ? HandleCursor.resizeRight : .resizeLeft).nsCursor) {
                                    NSEvent.pressedMouseButtons & 1 != 0
                                }
                            }
                            projectState.selectMIDIClip(trackId: track.id, clipId: target.id)
                            projectState.beginClipEdit()
                            trimStartTick = isStart ? target.startTick : target.endTick
                        }
                        let edgeSeconds = projectState.tempoMap.seconds(atTick: trimStartTick ?? 0)
                        let tick = projectState.snappedTick(
                            seconds: edgeSeconds + Double(value.translation.width / projectState.pixelsPerSecond)
                        )
                        if isStart {
                            projectState.trimMIDIClipStart(target, to: tick)
                        } else {
                            projectState.trimMIDIClipEnd(target, to: tick)
                        }
                    }
                    .onEnded { _ in
                        NSCursor.arrow.set()
                        trimStartTick = nil
                        coveredTrim = nil
                        projectState.endClipEdit()
                        projectState.audioEngine.syncAfterClipEdit(projectState.tracks, fxChannels: projectState.fxChannels)
                    }
            )
    }
}

/// The start or end of a clip where it lies under another one. The upper clip
/// shows a handle there, above its own body and below its own handles: the
/// lower clip's handle gets no clicks through it.
private struct CoveredEdge: Identifiable {
    struct ID: Hashable {
        let clipID: UUID
        let isStart: Bool
    }

    let id: ID
    /// In the upper clip, from its left edge.
    let x: CGFloat
    let width: CGFloat

    /// The edges of a clip from `start` to `end` (points from the upper
    /// clip's left edge) under an upper clip `upperWidth` wide. The `dragged`
    /// one stays wherever it goes: without its view the drag would end.
    static func edges(
        of clipID: UUID, start: CGFloat, end: CGFloat, under upperWidth: CGFloat,
        handleWidth: CGFloat, dragged: ID?
    ) -> [CoveredEdge] {
        [(true, start), (false, end - handleWidth)].compactMap { isStart, left in
            let id = ID(clipID: clipID, isStart: isStart)
            let x = max(0, left)
            let width = min(upperWidth, left + handleWidth) - x
            if width > 0 { return CoveredEdge(id: id, x: x, width: width) }
            return id == dragged ? CoveredEdge(id: id, x: min(x, upperWidth), width: 1) : nil
        }
    }
}

/// The small number at a clip's top left that shows its place in the
/// track's layer order (1 = bottom). Clicks pass through it.
private struct ClipLayerBadge: View {
    let number: Int?
    let clipWidth: CGFloat

    var body: some View {
        if let number, clipWidth >= 20 {
            Text(verbatim: "\(number)")
                .font(.system(size: 9, weight: .bold).monospacedDigit())
                .foregroundColor(.white)
                .padding(.horizontal, 3)
                .frame(minWidth: 12, minHeight: 11, maxHeight: 11)
                .background(RoundedRectangle(cornerRadius: 2.5).fill(Color(white: 0.12)))
                .overlay(RoundedRectangle(cornerRadius: 2.5).stroke(Color.white.opacity(0.45), lineWidth: 0.5))
                .fixedSize()
                .allowsHitTesting(false)
        }
    }
}

/// A short text in a box of its own after the layer number: the take a clip
/// was copied from, a change of its pitch. Clicks pass through it.
private struct ClipTextBadge: View {
    static let spacing: CGFloat = 3
    private static let font = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .bold)

    let text: String

    static func take(_ take: Int) -> String { "TAKE " + String(format: "%02d", take) }

    static func width(_ text: String) -> CGFloat {
        max(12, ceil((text as NSString).size(withAttributes: [.font: font]).width) + 6)
    }

    var body: some View {
        Text(verbatim: text)
            .font(Font(Self.font))
            .foregroundColor(.white)
            .padding(.horizontal, 3)
            .frame(minHeight: 11, maxHeight: 11)
            .background(RoundedRectangle(cornerRadius: 2.5).fill(Color(white: 0.12)))
            .overlay(RoundedRectangle(cornerRadius: 2.5).stroke(Color.white.opacity(0.45), lineWidth: 0.5))
            .fixedSize()
            .allowsHitTesting(false)
    }
}

/// A MIDI clip as the arranger draws it while it is dragged to another
/// track (dashed outline, as for audio clips).
struct MIDIClipDragImage: View {
    @ObservedObject var clip: MIDIClip
    let color: Color
    let tempoMap: TempoMap

    var body: some View {
        MIDIClipPreview(clip: clip, color: color, tempoMap: tempoMap, isSelected: true)
            .opacity(clip.isMuted ? 0.35 : 0.85)
            .overlay(
                RoundedRectangle(cornerRadius: 3)
                    .stroke(color.opacity(0.95), style: StrokeStyle(lineWidth: 2, dash: [6, 3]))
            )
    }
}

/// A MIDI clip drawn as its notes, the clip's pitch range filling its
/// height, up to a note thickness that still reads as a note.
private struct MIDIClipPreview: View {
    private static let maximumNoteHeight: CGFloat = 10

    @ObservedObject var clip: MIDIClip
    let color: Color
    let tempoMap: TempoMap
    var isSelected = false

    var body: some View {
        Canvas { context, size in
            let notes = clip.audibleNotes
            guard !notes.isEmpty, clip.lengthTicks > 0 else { return }
            let low = Int(notes.map(\.pitch).min() ?? 60)
            let high = Int(notes.map(\.pitch).max() ?? 60)
            let rows = CGFloat(max(1, high - low + 1))
            let available = size.height - 6
            let rowHeight = max(1, min(Self.maximumNoteHeight, available / rows))
            // A narrow pitch range sits in the middle of the clip.
            let top = 3 + max(0, (available - rows * rowHeight) / 2)
            // Notes lie where they sound: closer together where it is faster.
            let clipStart = tempoMap.seconds(atTick: clip.startTick)
            let scale = size.width / CGFloat(max(1e-9, tempoMap.seconds(atTick: clip.endTick) - clipStart))
            let place = { (contentTick: Int) in
                CGFloat(tempoMap.seconds(atTick: clip.timelineTick(ofContentTick: contentTick)) - clipStart) * scale
            }
            var path = Path()
            for note in notes where !note.isMuted {
                let x = place(note.startTick)
                let width = max(1, place(note.endTick) - x)
                let y = top + CGFloat(high - Int(note.pitch)) * rowHeight
                path.addRect(CGRect(x: x, y: y, width: min(width, size.width - x), height: max(1, rowHeight - 0.5)))
            }
            context.fill(path, with: .color(.white.opacity(0.85)))
        }
        .background(color.opacity(clip.isMuted ? 0.15 : (isSelected ? 0.75 : 0.45)))
        .overlay(RoundedRectangle(cornerRadius: 3).stroke(isSelected ? Color.white : color, lineWidth: isSelected ? 1.5 : 1))
        .clipShape(RoundedRectangle(cornerRadius: 3))
    }
}

/// The key shown next to a right-click menu item. It is only a label: the
/// key itself is handled by the main window's key monitor (`SpacebarHandler`)
/// and the piano roll, so it also works with the menu closed.
struct MenuShortcut {
    let key: String
    let modifiers: NSEvent.ModifierFlags

    static let cut = MenuShortcut(key: "x", modifiers: .command)
    static let copy = MenuShortcut(key: "c", modifiers: .command)
    static let paste = MenuShortcut(key: "v", modifiers: .command)
    static let selectAll = MenuShortcut(key: "a", modifiers: .command)
    /// Shown as ⌫.
    static let delete = MenuShortcut(key: String(Character(UnicodeScalar(UInt8(NSBackspaceCharacter)))), modifiers: [])
    static let split = MenuShortcut(key: "t", modifiers: .command)
    static let duplicate = MenuShortcut(key: "d", modifiers: .command)
    static let merge = MenuShortcut(key: "j", modifiers: .command)
    /// ⌘M. The Window menu's Minimize has no key in MyDAW (see MyDAWApp);
    /// plug-in windows still minimize with ⌘M.
    static let mute = MenuShortcut(key: "m", modifiers: .command)
}

final class ClosureMenuItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    init(_ title: String, symbol: String?, enabled: Bool, shortcut: MenuShortcut? = nil,
         handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: shortcut?.key ?? "")
        if let shortcut {
            keyEquivalentModifierMask = shortcut.modifiers
        }
        target = self
        isEnabled = enabled
        if let symbol {
            image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func run() {
        let handler = handler
        Task { @MainActor in handler() }
    }
}

/// Opens the menu from `menu` for right-clicks (and Control-clicks) on the
/// view it is the background of, with the click's x in that view.
struct LaneMenuMonitor: NSViewRepresentable {
    let menu: @MainActor (CGFloat) -> NSMenu?
    /// Asked first, with the click's place from the view's top left: a menu
    /// for something at that exact spot.
    var pointMenu: (@MainActor (CGPoint) -> NSMenu?)? = nil
    /// A left press, before the view's gestures see it: true uses it up.
    var press: (@MainActor (CGPoint, NSEvent.ModifierFlags) -> Bool)? = nil

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.menuProvider = menu
        view.pointMenuProvider = pointMenu
        view.pressHandler = press
        return view
    }

    func updateNSView(_ nsView: MonitorView, context: Context) {
        nsView.menuProvider = menu
        nsView.pointMenuProvider = pointMenu
        nsView.pressHandler = press
    }

    final class MonitorView: NSView {
        var menuProvider: (@MainActor (CGFloat) -> NSMenu?)?
        var pointMenuProvider: (@MainActor (CGPoint) -> NSMenu?)?
        var pressHandler: (@MainActor (CGPoint, NSEvent.ModifierFlags) -> Bool)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                removeMonitor()
            } else if monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
                    guard let self, !ClipStretcher.isRunning else { return event }
                    if self.usesPress(event) { return nil }
                    return self.handle(event) ?? event
                }
            }
        }

        /// Whether `pressHandler` used the left press up: the click then goes
        /// no further.
        private func usesPress(_ event: NSEvent) -> Bool {
            guard let pressHandler, event.type == .leftMouseDown,
                  let window, event.window === window, window.attachedSheet == nil,
                  let fromTop = shownPoint(of: event),
                  pressHandler(fromTop, event.modifierFlags) else { return false }
            // As with any click here, the keys mean the arranger from now on.
            window.makeFirstResponder(nil)
            return true
        }

        /// The event's place from the view's top left; nil outside the part
        /// shown on screen (scrolled away under the track headers or the
        /// ruler, or below the chat laid over the arranger).
        private func shownPoint(of event: NSEvent) -> CGPoint? {
            if let content = window?.contentView,
               ChatOverlayHost.covers(x: content.convert(event.locationInWindow, from: nil).x, in: content.bounds.width) {
                return nil
            }
            let point = convert(event.locationInWindow, from: nil)
            guard visibleRect.contains(point) else { return nil }
            return CGPoint(x: point.x, y: isFlipped ? point.y : bounds.height - point.y)
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            guard let window, event.window === window, window.attachedSheet == nil else { return event }
            if event.type == .leftMouseDown && !event.modifierFlags.contains(.control) { return event }
            guard let fromTop = shownPoint(of: event) else { return event }
            guard let menu = pointMenuProvider?(fromTop) ?? menuProvider?(fromTop.x) else { return event }
            NSMenu.popUpContextMenu(menu, with: event, for: self)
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

/// The take being recorded, redrawn as the playhead moves: other clips do
/// not observe the playhead.
private struct LiveRecordingClipView: View {
    @ObservedObject var clock: TransportClock
    let clip: AudioClip
    let track: AudioTrack
    let projectState: ProjectState
    let height: CGFloat
    let layerSpans: [ClipLayerSpan]

    var body: some View {
        AudioClipView(
            clip: clip,
            track: track,
            projectState: projectState,
            height: height,
            layerSpans: layerSpans,
            liveTime: clock.time
        )
    }
}

private struct AudioClipView: View {
    /// Zoom and track height: observed so this view follows them (see
    /// `ProjectState.timelineGeometry`).
    @EnvironmentObject var timelineGeometry: TimelineGeometry
    @ObservedObject var clip: AudioClip
    @ObservedObject var track: AudioTrack
    @ObservedObject var projectState: ProjectState
    @State private var dragStartTime: Double?
    @State private var dragStartLocationX: CGFloat?
    @State private var dragStartLocationY: CGFloat?
    @State private var dragTargetTrackId: UUID?
    @State private var isRangeDragging = false
    /// The press became a range selection, however short: not a click.
    @State private var didRangeDrag = false
    /// The press landed in the lower half of the clip (a range drag).
    @State private var pressedInLowerHalf = false
    /// The selection was already changed at mouse-down, so mouse-up leaves it.
    @State private var handledOnPress = false
    /// A trim edge is being dragged.
    @State private var isTrimming = false
    @State private var gainStartDB: Double?
    @State private var fadeInStartDuration: Double?
    @State private var fadeOutStartDuration: Double?
    /// Midpoint gain when a fade-curve handle drag began, and which fade.
    @State private var curveDragStartMidpoint: Double?
    @State private var curveDragIsFadeIn = true
    let height: CGFloat
    /// The lane's layering (`ClipLayering.spans`), shared by its clips.
    let layerSpans: [ClipLayerSpan]
    /// Place in the track's layer order (1 = bottom).
    let layerNumber: Int?
    /// The clips below that are heard through this one's fades.
    let crossfades: [CrossfadeLayer]
    /// The clips under this one in the layer order whose edges can be dragged.
    let clipsBelow: [AudioClip]
    /// The edge of a clip below that is being dragged.
    @State private var coveredTrim: CoveredEdge.ID?
    /// The playhead, passed in for the take being recorded only.
    let liveTime: Double?

    init(
        clip: AudioClip,
        track: AudioTrack,
        projectState: ProjectState,
        height: CGFloat,
        layerSpans: [ClipLayerSpan],
        layerNumber: Int? = nil,
        crossfades: [CrossfadeLayer] = [],
        clipsBelow: [AudioClip] = [],
        liveTime: Double? = nil
    ) {
        self.clip = clip
        self.track = track
        self.projectState = projectState
        self.height = height
        self.layerSpans = layerSpans
        self.layerNumber = layerNumber
        self.crossfades = crossfades
        self.clipsBelow = clipsBelow
        self.liveTime = liveTime
    }

    var body: some View {
        let audioEngine = projectState.audioEngine
        // The take being recorded: from the record start (also before a
        // punch-in, when the engine is not yet "recording") until its file
        // is finalized after stop.
        let isActiveClip = audioEngine.isRecordingTake(clip.id)
        let now = liveTime ?? audioEngine.currentTime
        let liveEndTime = audioEngine.isPunchRecording
            ? now
            : min(now, audioEngine.recordingTakePunchOut ?? now)
        // A punch take (also a rollback take, punched in at the playhead)
        // records the whole pass and is cut to the punch range on stop;
        // while it records, only the part inside the range is shown
        // (nothing before punch-in).
        let punchStartTime = audioEngine.recordingTakePunchIn
        let hiddenLead = isActiveClip ? max(0.0, (punchStartTime ?? clip.startTime) - clip.startTime) : 0.0
        let displayStartTime = clip.startTime + hiddenLead
        let liveDuration = max(0.0, liveEndTime - displayStartTime)
        let displayDuration = isActiveClip ? max(clip.duration - hiddenLead, liveDuration) : clip.duration
        let isHiddenBeforePunchIn = isActiveClip && hiddenLead > 0 && liveEndTime <= displayStartTime
        let clipWidth = max(4.0, CGFloat(displayDuration) * projectState.pixelsPerSecond)
        let isSelected = track.selectedClipIDs.contains(clip.id)
        let clipGainScale = CGFloat(pow(10.0, clip.gainDB / 20.0))
        // Not while the handle is held: it would vanish under the pointer when
        // the fade gets short enough to lie wholly under the upper clip.
        let fadeInLocked = fadeInStartDuration == nil && ClipLayering.isFadeLocked(
            layerSpans, clip: clip.id, atStart: true, duration: clip.fadeInDuration)
        let fadeOutLocked = fadeOutStartDuration == nil && ClipLayering.isFadeLocked(
            layerSpans, clip: clip.id, atStart: false, duration: clip.fadeOutDuration)
        let fadeInHandleProgress = ClipLayering.curveHandleProgress(
            layerSpans, clip: clip.id, atStart: true, duration: clip.fadeInDuration)
        let fadeOutHandleProgress = ClipLayering.curveHandleProgress(
            layerSpans, clip: clip.id, atStart: false, duration: clip.fadeOutDuration)
        let fadeInCurve = ClipLayering.resolvedCurve(layerSpans, clip: clip.id, atStart: true)
        let fadeOutCurve = ClipLayering.resolvedCurve(layerSpans, clip: clip.id, atStart: false)
        // While a clip is moved over this lane, or the start or end of one in
        // it is dragged, its clips show their plain waveforms, and nothing where they lie under another one, to line up
        // the zero crossings. The fades show again once it is dropped.
        let isMoving = projectState.clipDragPreview.map { preview in
            layerSpans.contains { preview.clipIDs.contains($0.id) }
        } ?? layerSpans.contains { projectState.trimmedClipIDs.contains($0.id) }
        let envelope = isActiveClip || isMoving ? nil : ClipLayering.envelope(layerSpans, clip: clip.id)
        // Where clips overlap, the top one draws what is heard, crossfades
        // included; the ones below draw nothing.
        let hiddenRanges = isActiveClip && !isMoving ? [] : ClipLayering.coveredRanges(layerSpans, clip: clip.id)
        let crossfades = isActiveClip || isMoving ? [] : self.crossfades

        if clip.isFileMissing {
            missingFileView
                .frame(width: clipWidth, height: max(20.0, height))
                .background(Color.red.opacity(0.12))
                .overlay(
                    RoundedRectangle(cornerRadius: 3)
                        .stroke(Color.red.opacity(0.85), lineWidth: isSelected ? 2 : 1)
                )
                .overlay(alignment: .topLeading) { layerBadge(clipWidth: clipWidth) }
                .contentShape(Rectangle())
                .onTapGesture {
                    selectOnClick()
                }
                .overlay(alignment: .topLeading) { coveredTrimHandles(width: clipWidth) }
                .offset(x: CGFloat(clip.startTime) * projectState.pixelsPerSecond)
        } else if (clip.hasWaveform || isActiveClip) && !isHiddenBeforePunchIn {
            // Drawn at the waveforms' zoom and track height, then stretched to
            // the box: while the zoom or height changes, only the stretch
            // follows and the waveform is drawn again once the change stops.
            let renderPixelsPerSecond = projectState.waveformRenderPixelsPerSecond
            let renderWidth = max(4.0, CGFloat(displayDuration) * renderPixelsPerSecond)
            let boxHeight = max(20.0, height)
            let renderHeight = max(20.0, height
                + TrackHeaderView.rowHeight(for: track, scale: projectState.waveformRenderTrackHeightScale)
                - TrackHeaderView.rowHeight(for: track, scale: projectState.trackHeightScale))
            // While the zoom or track height is changing, the handles are left
            // out: they are not used then, and each one is several views to
            // move on every step for every clip on screen.
            let isGeometryPreview = renderPixelsPerSecond != projectState.pixelsPerSecond
                || projectState.waveformRenderTrackHeightScale != projectState.trackHeightScale
            Group {
                if track.channelMode == .stereo {
                    VStack(spacing: 1) {
                        WaveformCanvas(
                            waveformCache: clip.waveformCache,
                            trackColor: track.color,
                            sampleRate: clip.sampleRate,
                            pixelsPerSecond: renderPixelsPerSecond,
                            sampleOffset: clip.sourceStartTime + hiddenLead,
                            visibleDuration: displayDuration,
                            channelIndex: 0,
                            verticalScale: projectState.waveformVerticalScale * clipGainScale,
                            envelope: envelope,
                            hiddenRanges: hiddenRanges,
                            crossfades: crossfades,
                            crossfadeScale: projectState.waveformVerticalScale,
                            drawWindow: projectState.waveformDrawWindow,
                            timelineOrigin: displayStartTime,
                            scalePreview: projectState.waveformScalePreview
                        )
                        .equatable()
                        WaveformCanvas(
                            waveformCache: clip.waveformCache,
                            trackColor: track.color,
                            sampleRate: clip.sampleRate,
                            pixelsPerSecond: renderPixelsPerSecond,
                            sampleOffset: clip.sourceStartTime + hiddenLead,
                            visibleDuration: displayDuration,
                            channelIndex: 1,
                            verticalScale: projectState.waveformVerticalScale * clipGainScale,
                            envelope: envelope,
                            hiddenRanges: hiddenRanges,
                            crossfades: crossfades,
                            crossfadeScale: projectState.waveformVerticalScale,
                            drawWindow: projectState.waveformDrawWindow,
                            timelineOrigin: displayStartTime,
                            scalePreview: projectState.waveformScalePreview
                        )
                        .equatable()
                    }
                } else {
                    WaveformCanvas(
                        waveformCache: clip.waveformCache,
                        trackColor: track.color,
                        sampleRate: clip.sampleRate,
                        pixelsPerSecond: renderPixelsPerSecond,
                        sampleOffset: clip.sourceStartTime + hiddenLead,
                        visibleDuration: displayDuration
                        , verticalScale: projectState.waveformVerticalScale * clipGainScale,
                        envelope: envelope,
                        hiddenRanges: hiddenRanges,
                        crossfades: crossfades,
                        crossfadeScale: projectState.waveformVerticalScale,
                        drawWindow: projectState.waveformDrawWindow,
                        timelineOrigin: displayStartTime,
                        scalePreview: projectState.waveformScalePreview
                    )
                    .equatable()
                }
            }
            .frame(width: renderWidth, height: renderHeight)
            .scaleEffect(x: clipWidth / renderWidth, y: boxHeight / renderHeight, anchor: .topLeading)
            .frame(width: clipWidth, height: boxHeight, alignment: .topLeading)
            .clipped()
            .frame(width: clipWidth, height: max(20.0, height))
            .background(track.color.opacity(0.08))
            .overlay {
                if !isMoving {
                    // A fade lying wholly under other clips has no line: it
                    // would show through them.
                    let fadeInHidden = ClipLayering.isFadeCovered(
                        layerSpans, clip: clip.id, atStart: true, duration: clip.fadeInDuration)
                    let fadeOutHidden = ClipLayering.isFadeCovered(
                        layerSpans, clip: clip.id, atStart: false, duration: clip.fadeOutDuration)
                    FadeLinesOverlay(
                        fadeInWidth: fadeInHidden ? 0 : CGFloat(clip.fadeInDuration) * projectState.pixelsPerSecond,
                        fadeOutWidth: fadeOutHidden ? 0 : CGFloat(clip.fadeOutDuration) * projectState.pixelsPerSecond,
                        fadeInCurve: fadeInCurve,
                        fadeOutCurve: fadeOutCurve
                    )
                }
            }
            .overlay {
                if !isActiveClip {
                    coveredOverlay(spans: layerSpans, width: clipWidth)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 3)
                    .stroke(isSelected ? Color.white : track.color.opacity(0.9), lineWidth: isSelected ? 2 : 1)
            )
            // An open hand over the upper half, where a drag moves the clip, and
            // the text pointer over the lower half, where it selects a range.
            // A take's lane has these pointers itself.
            .overlay {
                if track.kind != .take {
                    VStack(spacing: 0) {
                        Color.clear
                            .contentShape(Rectangle())
                            .hoverCursor(.openHand)
                        Color.clear
                            .contentShape(Rectangle())
                            .hoverCursor(.iBeam)
                    }
                }
            }
            // Under every handle, so all of them stay visible and usable.
            .overlay(alignment: .topLeading) { layerBadge(clipWidth: clipWidth) }
            .overlay(alignment: .topLeading) {
                if !isGeometryPreview { coveredTrimHandles(width: clipWidth) }
            }
            .overlay(alignment: .leading) {
                if !isGeometryPreview {
                    trimHandle(cursor: .resizeRight)
                        .gesture(trimGesture(of: clip, atStart: true))
                }
            }
            .overlay(alignment: .trailing) {
                if !isGeometryPreview {
                    trimHandle(cursor: .resizeLeft)
                        .gesture(trimGesture(of: clip, atStart: false))
                }
            }
            .overlay(alignment: .top) {
                if !isGeometryPreview {
                    gainHandle
                        .gesture(gainGesture)
                }
            }
            .overlay(alignment: .topLeading) {
                if !fadeInLocked && !isGeometryPreview && !isMoving {
                    fadeInHandle
                        .offset(x: CGFloat(clip.fadeInDuration) * projectState.pixelsPerSecond - 8.0, y: -8.0)
                        .gesture(fadeInGesture)
                }
            }
            .overlay(alignment: .topTrailing) {
                if !fadeOutLocked && !isGeometryPreview && !isMoving {
                    fadeOutHandle
                        .offset(x: -CGFloat(clip.fadeOutDuration) * projectState.pixelsPerSecond + 8.0, y: -8.0)
                        .gesture(fadeOutGesture)
                }
            }
            // Curve handles sit on the middle of each fade line; dragging one
            // up or down bends the curve, double-click returns it to Auto.
            .overlay(alignment: .topLeading) {
                let fadeWidth = CGFloat(clip.fadeInDuration) * projectState.pixelsPerSecond
                if !fadeInLocked && !isActiveClip && !isGeometryPreview && !isMoving && fadeWidth >= 16.0 {
                    curveHandle
                        .offset(
                            x: fadeWidth * fadeInHandleProgress - 10.0,
                            y: curveHandleY(fadeInCurve, at: fadeInHandleProgress) - 10.0
                        )
                        .gesture(curveGesture(atStart: true, resolved: fadeInCurve))
                        .simultaneousGesture(TapGesture(count: 2).onEnded { resetCurve(atStart: true) })
                }
            }
            .overlay(alignment: .topTrailing) {
                let fadeWidth = CGFloat(clip.fadeOutDuration) * projectState.pixelsPerSecond
                if !fadeOutLocked && !isActiveClip && !isGeometryPreview && !isMoving && fadeWidth >= 16.0 {
                    curveHandle
                        .offset(
                            x: -fadeWidth * fadeOutHandleProgress + 10.0,
                            y: curveHandleY(fadeOutCurve, at: fadeOutHandleProgress) - 10.0
                        )
                        .gesture(curveGesture(atStart: false, resolved: fadeOutCurve))
                        .simultaneousGesture(TapGesture(count: 2).onEnded { resetCurve(atStart: false) })
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 3))
            // Value tooltips sit outside the clip shape so they are not cut off
            // at the clip edge while a handle is being dragged.
            .overlay(alignment: .topLeading) {
                if fadeInStartDuration != nil {
                    EditValueTooltip(text: String(localized: "Fade In \(Self.formatFadeTime(clip.fadeInDuration))"))
                        .offset(x: CGFloat(clip.fadeInDuration) * projectState.pixelsPerSecond + 8.0, y: 2.0)
                }
            }
            .overlay(alignment: .topTrailing) {
                if fadeOutStartDuration != nil {
                    EditValueTooltip(text: String(localized: "Fade Out \(Self.formatFadeTime(clip.fadeOutDuration))"))
                        .offset(x: -CGFloat(clip.fadeOutDuration) * projectState.pixelsPerSecond - 8.0, y: 2.0)
                }
            }
            .overlay(alignment: .topLeading) {
                if curveDragStartMidpoint != nil {
                    let isFadeIn = curveDragIsFadeIn
                    let curve = isFadeIn ? fadeInCurve : fadeOutCurve
                    let fadeWidth = CGFloat(isFadeIn ? clip.fadeInDuration : clip.fadeOutDuration) * projectState.pixelsPerSecond
                    let progress = isFadeIn ? fadeInHandleProgress : fadeOutHandleProgress
                    let handleX = isFadeIn ? fadeWidth * progress : clipWidth - fadeWidth * progress
                    EditValueTooltip(text: Self.formatCurve(curve))
                        .offset(
                            x: handleX + 12.0,
                            y: curveHandleY(curve, at: progress) - 8.0
                        )
                }
            }
            .overlay(alignment: .top) {
                if gainStartDB != nil {
                    EditValueTooltip(text: Self.formatGain(clip.gainDB))
                        .offset(x: 50.0, y: 2.0)
                }
            }
            .zIndex(fadeInStartDuration != nil || fadeOutStartDuration != nil || gainStartDB != nil || curveDragStartMidpoint != nil ? 1 : 0)
            .opacity(clip.isMuted ? 0.35 : 1.0)
            .opacity(projectState.clipDragPreview?.clipIDs.contains(clip.id) == true ? 0 : 1)
            .contentShape(Rectangle())
            .gesture(
                    // 1 point, so a range starts at once; moving the clip
                    // starts later (`moveStartDistance`).
                    DragGesture(minimumDistance: 1, coordinateSpace: .named("timelineScroll"))
                    .onChanged { value in
                            let pixelsPerSecond = projectState.pixelsPerSecond
                            if dragStartTime == nil && !isRangeDragging {
                                let modifiers = NSEvent.modifierFlags
                                if modifiers.contains(.command) || pressedInLowerHalf {
                                    // Cmd-drag, or a drag from the lower half of the
                                    // waveform (as in a take), selects a time range.
                                    // With a key held a click adds to the selection,
                                    // so it may shake a little.
                                    guard modifiers.isDisjoint(with: [.command, .shift]) || !value.isClick else { return }
                                    isRangeDragging = true
                                    didRangeDrag = true
                                    projectState.beginTimeSelection(
                                        atTime: Double(value.startLocation.x / pixelsPerSecond),
                                        timelineY: value.startLocation.y
                                    )
                                } else {
                                    guard value.distance >= Self.moveStartDistance else { return }
                                    projectState.beginClipEdit()
                                    if !track.selectedClipIDs.contains(clip.id) {
                                        if modifiers.contains(.shift) {
                                            projectState.toggleClipSelection(trackId: track.id, clipId: clip.id)
                                        } else {
                                            projectState.selectClip(trackId: track.id, clipId: clip.id)
                                        }
                                    }
                                    projectState.beginGroupDrag()
                                    if modifiers.contains(.option) {
                                        projectState.duplicateSelectedClipsInPlace()
                                    }
                                    dragStartTime = clip.startTime
                                    dragStartLocationX = value.startLocation.x
                                    dragTargetTrackId = track.id
                                    dragStartLocationY = value.startLocation.y
                                    projectState.beginClipDragPreview()
                                    DragCursor.hold(.openHand) { [weak projectState] in
                                        projectState?.clipDragPreview != nil
                                    }
                                }
                            }
                            if isRangeDragging {
                                projectState.updateTimeSelection(
                                    toTime: Double(value.location.x / pixelsPerSecond),
                                    timelineY: value.location.y
                                )
                                return
                            }
                            let initialStartTime = dragStartTime ?? clip.startTime
                            let initialLocationX = dragStartLocationX ?? value.startLocation.x
                            let horizontalDelta = value.location.x - initialLocationX
                            let rawStartTime = initialStartTime + Double(horizontalDelta / pixelsPerSecond)
                            // Shift keeps the clips at their time, to move
                            // them straight up or down.
                            let newStartTime = NSEvent.modifierFlags.contains(.shift)
                                ? initialStartTime
                                : projectState.snappedTimelineTime(rawStartTime)
                            projectState.updateGroupDrag(delta: newStartTime - initialStartTime)
                            let targetTrackId = projectState.trackID(atTimelineY: value.location.y)
                            dragTargetTrackId = targetTrackId
                            // Sideways only until the pointer leaves the clip's
                            // own track, as for MIDI clips.
                            projectState.updateClipDragPreview(
                                verticalOffset: targetTrackId == track.id
                                    ? 0
                                    : value.location.y - (dragStartLocationY ?? value.startLocation.y),
                                trackDelta: trackDelta(to: targetTrackId)
                            )
                    }
                    .onEnded { value in
                            if isRangeDragging {
                                isRangeDragging = false
                                projectState.endTimeSelection()
                                // Hardly moved: a click.
                                if value.isClick { selectOnClick() }
                                return
                            }
                            guard dragStartTime != nil else { return }
                            projectState.endGroupDrag(trackDelta: trackDelta(to: dragTargetTrackId))
                            dragStartTime = nil
                            dragStartLocationX = nil
                            dragTargetTrackId = nil
                            dragStartLocationY = nil
                            projectState.endClipDragPreview()
                            projectState.endClipEdit()
                            projectState.audioEngine.syncAfterClipEdit(
                                projectState.tracks,
                                fxChannels: projectState.fxChannels
                            )
                    }
            )
            // Selected at mouse-down; a tap gesture waited for the mouse-up.
            .onPress(clickTolerance: 10, down: pressDown, up: pressUp)
            // Where the press lands: the lower half selects a range, the
            // upper half moves the clip.
            .simultaneousGesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { value in
                        let isLower = value.startLocation.y > max(20.0, height) / 2.0
                        if pressedInLowerHalf != isLower { pressedInLowerHalf = isLower }
                    }
            )
            // The take being recorded cannot be moved, trimmed or faded
            // until its file is finalized.
            .allowsHitTesting(!isActiveClip)
            .offset(x: CGFloat(displayStartTime) * projectState.pixelsPerSecond)
        }
    }

    /// Tracks from this clip's track to the one under the pointer; 0 when the
    /// pointer is outside every track.
    private func trackDelta(to destinationTrackId: UUID?) -> Int {
        let tracks = projectState.visibleTracks
        guard let destinationTrackId,
              let from = tracks.firstIndex(where: { $0.id == track.id }),
              let to = tracks.firstIndex(where: { $0.id == destinationTrackId }) else { return 0 }
        return to - from
    }

    /// Darkens the parts of this clip fully hidden by clips layered above it
    /// (where its waveform is drawn flat, since nothing of it is heard).
    private func coveredOverlay(spans: [ClipLayerSpan], width: CGFloat) -> some View {
        let start = clip.startTime
        let pps = projectState.pixelsPerSecond
        let hidden = ClipLayering.segments(spans, clip: clip.id).filter { $0.kind == .hidden }
        return Canvas { context, size in
            for segment in hidden {
                let x0 = CGFloat(segment.start - start) * pps
                let x1 = CGFloat(segment.end - start) * pps
                guard x1 > x0 else { continue }
                context.fill(Path(CGRect(x: x0, y: 0, width: x1 - x0, height: size.height)), with: .color(.black.opacity(0.55)))
            }
        }
        .frame(width: width)
        .allowsHitTesting(false)
    }

    /// Below the fade dot, whose hit area reaches 8 points down.
    private func layerBadge(clipWidth: CGFloat) -> some View {
        // Those that lie inside the clip, with the same margin at both ends.
        var room = clipWidth - 8 - (layerNumber.map { ClipTextBadge.width("\($0)") + ClipTextBadge.spacing } ?? 0)
        let texts = [clip.tempo?.ara.map { _ in "ARA" }, clip.tempo?.pitch?.label, clip.sourceTakeNumber.map(ClipTextBadge.take)].compactMap { $0 }.filter { text in
            let width = ClipTextBadge.width(text)
            guard width <= room else { return false }
            room -= width + ClipTextBadge.spacing
            return true
        }
        return HStack(spacing: ClipTextBadge.spacing) {
            ClipLayerBadge(number: layerNumber, clipWidth: clipWidth)
            ForEach(texts, id: \.self) { ClipTextBadge(text: $0) }
            if clip.tempo?.isStretched == true, clipWidth >= 70, texts.isEmpty || room >= 13 {
                Image(systemName: "metronome")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 13, height: 11)
                    .background(RoundedRectangle(cornerRadius: 2.5).fill(Color(white: 0.12)))
                    .overlay(RoundedRectangle(cornerRadius: 2.5).stroke(Color.white.opacity(0.45), lineWidth: 0.5))
                    .allowsHitTesting(false)
            }
        }
        .offset(x: 4, y: 8)
    }

    private var missingFileView: some View {
        VStack(spacing: 4) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.red.opacity(0.9))
            Text("The recording file cannot be found.")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.white.opacity(0.9))
            Text(clip.fileURL.lastPathComponent)
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(.white.opacity(0.7))
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Plain click selects only this clip; Shift- or Cmd-click adds it to or
    /// removes it from the selection.
    /// Mouse-down on an unselected clip selects it (Shift adds). Cmd waits
    /// for mouse-up, as Cmd-drag selects a time range instead.
    /// How far (points) the pointer goes before the clip or its edge moves,
    /// so a click does not shift it.
    private static let moveStartDistance: CGFloat = 10

    private func pressDown() {
        let modifiers = NSEvent.modifierFlags
        let isSelected = track.selectedClipIDs.contains(clip.id)
        didRangeDrag = false
        handledOnPress = !modifiers.contains(.command) && !isSelected
        guard handledOnPress else { return }
        if modifiers.contains(.shift) {
            projectState.toggleClipSelection(trackId: track.id, clipId: clip.id)
        } else {
            projectState.selectClip(trackId: track.id, clipId: clip.id)
        }
    }

    /// Mouse-up without a drag: the click as before (Cmd / Shift toggle,
    /// otherwise the only selection), unless mouse-down already selected.
    /// A press on a selected clip waits for this, so it can still drag the
    /// whole selection.
    private func pressUp(isClick: Bool) {
        defer { handledOnPress = false }
        guard isClick, !handledOnPress, !didRangeDrag else { return }
        selectOnClick()
    }

    private func selectOnClick() {
        let modifiers = NSEvent.modifierFlags
        if modifiers.contains(.command) || modifiers.contains(.shift) {
            projectState.toggleClipSelection(trackId: track.id, clipId: clip.id)
        } else {
            projectState.selectClip(trackId: track.id, clipId: clip.id)
        }
    }

    /// Middle of a curve handle. In a take it stays in the upper half, off
    /// the fade line when the curve is low: the lower half selects ranges.
    private func curveHandleY(_ curve: FadeCurve, at progress: Double) -> CGFloat {
        let y = max(20.0, height) * CGFloat(1.0 - curve.value(progress))
        return track.kind == .take ? min(y, max(0.0, height / 2.0 - 8.0)) : y
    }

    /// Not drawn: the clip's own edge is the handle, and the pointer turns
    /// into a resize arrow over it. Upper half only in a take.
    private func trimHandle(cursor: HandleCursor, width: CGFloat = trimHandleWidth) -> some View {
        Color.clear
            .frame(width: width)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .hoverCursor(cursor)
            // Its top is left to the fade dots, which reach over it there.
            .background(TrimCursorTracker(cursor: cursor, resetsOnExit: track.kind != .take).padding(.top, 8))
            .padding(.bottom, track.kind == .take ? height / 2.0 : 0.0)
    }

    private static let trimHandleWidth: CGFloat = 10

    /// Handles for the start and end of the clips below, where they lie under
    /// this clip.
    private func coveredTrimHandles(width: CGFloat) -> some View {
        let pps = projectState.pixelsPerSecond
        let edges = clipsBelow.flatMap { below in
            let start = CGFloat(below.startTime - clip.startTime) * pps
            return CoveredEdge.edges(
                of: below.id, start: start, end: start + max(4.0, CGFloat(below.duration) * pps),
                under: width, handleWidth: Self.trimHandleWidth, dragged: coveredTrim)
        }
        return ForEach(edges) { edge in
            if let target = clipsBelow.first(where: { $0.id == edge.id.clipID }) {
                trimHandle(cursor: edge.id.isStart ? .resizeRight : .resizeLeft, width: edge.width)
                    .offset(x: edge.x)
                    .gesture(trimGesture(of: target, atStart: edge.id.isStart))
            }
        }
    }

    private var gainHandle: some View {
        Capsule()
            .fill(Color.white.opacity(0.95))
            .frame(width: 8.5, height: 5)
            .padding(.vertical, 4)
            .padding(.horizontal, 7.75)
            .contentShape(Rectangle())
            .hoverCursor(.resizeUpDown)
    }

    // Hit area centred on the dot and kept small, so it does not reach
    // down over the trim edge below it.
    private var fadeInHandle: some View {
        Circle()
            .fill(Color.white.opacity(0.95))
            .frame(width: 10, height: 10)
            .shadow(color: .black.opacity(0.5), radius: 2)
            .frame(width: 16, height: 16)
            .contentShape(Rectangle())
            .hoverCursor(.pointingHand)
    }

    // Hit area centred on the dot and kept small, so it does not reach
    // down over the trim edge below it.
    private var fadeOutHandle: some View {
        Circle()
            .fill(Color.white.opacity(0.95))
            .frame(width: 10, height: 10)
            .shadow(color: .black.opacity(0.5), radius: 2)
            .frame(width: 16, height: 16)
            .contentShape(Rectangle())
            .hoverCursor(.pointingHand)
    }

    // minimumDistance 0 so the value tooltip appears on mouse-down, before any movement.
    private var curveHandle: some View {
        Rectangle()
            .fill(Color.white.opacity(0.95))
            .frame(width: 8, height: 8)
            .rotationEffect(.degrees(45))
            .shadow(color: .black.opacity(0.5), radius: 2)
            .frame(width: 20, height: 20)
            .contentShape(Rectangle())
            .hoverCursor(.pointingHand)
    }

    /// Vertical drag moves the fade's halfway point: up bows the curve up.
    private func curveGesture(atStart: Bool, resolved: FadeCurve) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if curveDragStartMidpoint == nil {
                    projectState.beginClipHandleEdit(clip, on: track)
                    curveDragStartMidpoint = resolved.midpointGain
                    curveDragIsFadeIn = atStart
                }
                let start = curveDragStartMidpoint ?? resolved.midpointGain
                let curve = FadeCurve.withMidpoint(start - Double(value.translation.height / max(20.0, height)))
                projectState.clipHandleEdit?.setCurve(atStart: atStart, curve)
            }
            .onEnded { _ in
                curveDragStartMidpoint = nil
                projectState.endClipHandleEdit()
            }
    }

    private func resetCurve(atStart: Bool) {
        projectState.beginClipHandleEdit(clip, on: track)
        projectState.clipHandleEdit?.setCurve(atStart: atStart, .auto)
        projectState.endClipHandleEdit()
    }

    private var gainGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if gainStartDB == nil {
                    projectState.beginClipHandleEdit(clip, on: track)
                    gainStartDB = clip.gainDB
                }
                let sensitivity = 24.0 / 80.0
                // From -∞ the drag starts at the lowest finite gain.
                let start = gainStartDB ?? clip.gainDB
                let base = start.isFinite ? start : AudioClip.silenceGainDB
                projectState.clipHandleEdit?.setGain(base - Double(value.translation.height) * sensitivity)
            }
            .onEnded { _ in
                gainStartDB = nil
                projectState.endClipHandleEdit()
            }
    }

    private var fadeInGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("timeline"))
            .onChanged { value in
                if fadeInStartDuration == nil {
                    projectState.beginClipHandleEdit(clip, on: track)
                    fadeInStartDuration = clip.fadeInDuration
                }
                let initial = fadeInStartDuration ?? clip.fadeInDuration
                let duration = min(
                    clip.duration,
                    max(0.0, initial + Double(value.translation.width / projectState.pixelsPerSecond))
                )
                projectState.clipHandleEdit?.setFade(atStart: true, duration)
            }
            .onEnded { _ in
                fadeInStartDuration = nil
                projectState.endClipHandleEdit()
            }
    }

    private var fadeOutGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("timeline"))
            .onChanged { value in
                if fadeOutStartDuration == nil {
                    projectState.beginClipHandleEdit(clip, on: track)
                    fadeOutStartDuration = clip.fadeOutDuration
                }
                let initial = fadeOutStartDuration ?? clip.fadeOutDuration
                let duration = min(
                    clip.duration,
                    max(0.0, initial - Double(value.translation.width / projectState.pixelsPerSecond))
                )
                projectState.clipHandleEdit?.setFade(atStart: false, duration)
            }
            .onEnded { _ in
                fadeOutStartDuration = nil
                projectState.endClipHandleEdit()
            }
    }

    /// Drags the start or end of `target`: this clip, or one below whose edge
    /// lies under this clip.
    private func trimGesture(of target: AudioClip, atStart: Bool) -> some Gesture {
        let cursor: HandleCursor = atStart ? .resizeRight : .resizeLeft
        return DragGesture(minimumDistance: 1, coordinateSpace: .named("timeline"))
            .onChanged { value in
                guard isTrimming || value.distance >= Self.moveStartDistance else { return }
                cursor.nsCursor.set()
                if !isTrimming {
                    if target !== clip {
                        coveredTrim = CoveredEdge.ID(clipID: target.id, isStart: atStart)
                        // Not a click on this clip at mouse-up.
                        didRangeDrag = true
                        DragCursor.hold(cursor.nsCursor) { NSEvent.pressedMouseButtons & 1 != 0 }
                    }
                    projectState.beginClipTrim(target, on: track, atStart: atStart)
                    isTrimming = true
                }
                // Past the file's first sample (or the minimum length) the
                // edge stops instead of the clip moving.
                let time = projectState.snappedTimelineTime(
                    max(0.0, Double(value.location.x / projectState.pixelsPerSecond)))
                if atStart {
                    projectState.clipHandleEdit?.trimStart(to: time)
                } else {
                    projectState.clipHandleEdit?.trimEnd(to: time)
                }
            }
            .onEnded { _ in
                resetResizeState()
                projectState.endClipHandleEdit()
            }
    }

    private static func formatFadeTime(_ seconds: Double) -> String {
        seconds < 1.0
            ? String(format: "%.0f ms", seconds * 1000.0)
            : String(format: "%.2f s", seconds)
    }

    /// Curve readout: gain at the fade's halfway point, plus its name.
    private static func formatCurve(_ curve: FadeCurve) -> String {
        let midpointDB = String(format: "%.1f", 20.0 * log10(curve.midpointGain))
        return String(localized: "Mid \(midpointDB) dB  \(curve.title)")
    }

    private static func formatGain(_ gainDB: Double) -> String {
        gainDB.isFinite ? String(format: "%+.1f dB", abs(gainDB) < 0.05 ? 0.0 : gainDB) : "-∞ dB"
    }

    private func resetResizeState() {
        isTrimming = false
        coveredTrim = nil
        gainStartDB = nil
        fadeInStartDuration = nil
        fadeOutStartDuration = nil
    }
}

/// Small value readout shown next to a handle while it is being dragged.
/// Calls `down` at mouse-down and `up` at mouse-up; `up` gets whether the
/// pointer stayed within `clickTolerance` points (a click, not a drag). It
/// runs alongside the view's other gestures.
private struct PressModifier: ViewModifier {
    let clickTolerance: CGFloat
    let down: () -> Void
    let up: (_ isClick: Bool) -> Void
    @State private var isPressed = false

    func body(content: Content) -> some View {
        content.simultaneousGesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { _ in
                    guard !isPressed else { return }
                    isPressed = true
                    down()
                }
                .onEnded { value in
                    isPressed = false
                    up(hypot(value.translation.width, value.translation.height) < clickTolerance)
                }
        )
    }
}

private extension DragGesture.Value {
    var distance: CGFloat { hypot(translation.width, translation.height) }
    /// So short a range drag is meant as a click.
    var isClick: Bool { distance < 3 }
}

private extension View {
    func onPress(clickTolerance: CGFloat, down: @escaping () -> Void,
                 up: @escaping (_ isClick: Bool) -> Void) -> some View {
        modifier(PressModifier(clickTolerance: clickTolerance, down: down, up: up))
    }
}

private struct EditValueTooltip: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundColor(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.black.opacity(0.8))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 3)
                    .stroke(Color.white.opacity(0.35), lineWidth: 0.5)
            )
            .fixedSize()
            .allowsHitTesting(false)
    }
}


/// The lower half of a take's lane, over its clips: dragging selects a time
/// range in this take, a click clears the selection. The upper half keeps the
/// clip editing.
private struct TakeRangeArea: View {
    @ObservedObject var take: AudioTrack
    let projectState: ProjectState

    var body: some View {
        Rectangle()
            .fill(Color.black.opacity(0.12))
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(Color.white.opacity(0.18))
                    .frame(height: 0.5)
            }
            .background(TakeRangeCursorTracker())
            .contentShape(Rectangle())
            .hoverCursor(.iBeam)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .named("timelineScroll"))
                    .onChanged { value in
                        let pps = projectState.pixelsPerSecond
                        if projectState.timeSelectionAnchor == nil {
                            projectState.beginTimeSelection(
                                atTime: Double(value.startLocation.x / pps),
                                timelineY: value.startLocation.y
                            )
                        }
                        projectState.updateTimeSelection(
                            toTime: Double(value.location.x / pps),
                            timelineY: value.startLocation.y
                        )
                    }
                    .onEnded { value in
                        projectState.endTimeSelection()
                        // Hardly moved: a click.
                        if value.isClick { projectState.timeSelection = nil }
                    }
            )
            .onTapGesture {
                projectState.clearSelection()
                projectState.selectedTrackId = take.id
            }
    }
}

/// An open hand over the upper half of a take's lane, where clips are moved.
/// The handles and the lower half show their own pointers over it.
private struct TakeLaneCursor: ViewModifier {
    let isTake: Bool
    let rowHeight: CGFloat

    func body(content: Content) -> some View {
        if !isTake {
            content
        } else if #available(macOS 15.0, *) {
            content.pointerStyle(.grabIdle)
        } else {
            content.onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    // Only over the plain arrow, not over a handle's pointer.
                    if location.y < rowHeight / 2.0, NSCursor.current == .arrow { NSCursor.openHand.set() }
                case .ended: NSCursor.arrow.set()
                }
            }
        }
    }
}

/// Pointer shape shown while the pointer is over a handle.
private enum HandleCursor {
    /// Time range selection.
    case iBeam
    /// Moving a clip.
    case openHand
    /// Clip start: the arrow points right only.
    case resizeRight
    /// Clip end: the arrow points left only.
    case resizeLeft
    /// Clip gain: up and down.
    case resizeUpDown
    case pointingHand

    var nsCursor: NSCursor {
        switch self {
        case .resizeRight:
            if #available(macOS 15.0, *) { return .columnResize(directions: .right) }
            return .resizeRight
        case .resizeLeft:
            if #available(macOS 15.0, *) { return .columnResize(directions: .left) }
            return .resizeLeft
        case .resizeUpDown: return .resizeUpDown
        case .pointingHand: return .pointingHand
        case .iBeam: return .iBeam
        case .openHand: return .openHand
        }
    }
}

/// Shows a cursor while the pointer is over the view. A cursor pushed from
/// `onHover` is put back to the arrow at once by the hosting view, so macOS
/// 15 and later use `pointerStyle`, and older systems set it again on every
/// pointer move.
private struct HoverCursor: ViewModifier {
    let cursor: HandleCursor

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.pointerStyle(pointerStyle)
        } else {
            content.onContinuousHover { phase in
                switch phase {
                case .active: cursor.nsCursor.set()
                case .ended: NSCursor.arrow.set()
                }
            }
        }
    }

    @available(macOS 15.0, *)
    private var pointerStyle: PointerStyle {
        switch cursor {
        case .resizeRight: return .columnResize(directions: .trailing)
        case .resizeLeft: return .columnResize(directions: .leading)
        case .resizeUpDown: return .rowResize
        case .pointingHand: return .link
        case .iBeam: return .horizontalText
        case .openHand: return .grabIdle
        }
    }
}

/// Keeps a pointer shape during a drag. The hosting view sets its own pointer
/// again after every layout, the arrow once the dragged view is hidden, so
/// this sets the shape last in each turn of the run loop.
@MainActor
private enum DragCursor {
    /// Shows `cursor` for as long as `isDragging` is true.
    static func hold(_ cursor: NSCursor, while isDragging: @escaping @MainActor () -> Bool) {
        let observer = CFRunLoopObserverCreateWithHandler(
            nil, CFRunLoopActivity.beforeWaiting.rawValue, true, .max
        ) { observer, _ in
            MainActor.assumeIsolated {
                if isDragging() {
                    if NSCursor.current != cursor { cursor.set() }
                } else {
                    CFRunLoopObserverInvalidate(observer)
                }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        cursor.set()
    }
}

/// The trim edges' pointer also from AppKit. SwiftUI's pointer style alone
/// was left out now and then, as when a plug-in window had the keyboard; this
/// tracks the pointer in any window state and takes no clicks.
private struct TrimCursorTracker: NSViewRepresentable {
    let cursor: HandleCursor
    /// Off in a take, whose lane has a pointer of its own to go back to.
    var resetsOnExit = true

    func makeNSView(context: Context) -> TrackerView {
        let view = TrackerView()
        view.cursor = cursor.nsCursor
        view.resetsOnExit = resetsOnExit
        return view
    }

    func updateNSView(_ nsView: TrackerView, context: Context) {
        nsView.cursor = cursor.nsCursor
        nsView.resetsOnExit = resetsOnExit
    }

    final class TrackerView: NSView {
        var cursor = NSCursor.arrow
        var resetsOnExit = true

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                owner: self
            ))
        }

        // During a drag the pointer belongs to whatever is being dragged.
        private var isButtonDown: Bool { NSEvent.pressedMouseButtons != 0 }

        override func mouseEntered(with event: NSEvent) {
            if !isButtonDown { cursor.set() }
        }

        override func mouseMoved(with event: NSEvent) {
            if !isButtonDown { cursor.set() }
        }

        override func mouseExited(with event: NSEvent) {
            if !isButtonDown && resetsOnExit { NSCursor.arrow.set() }
        }
    }
}

/// The text pointer over a take's lower half also from AppKit. With SwiftUI's
/// pointer style alone it was now and then the arrow, which the hosting view
/// sets again after a layout. No handle lies over this area, so the pointer
/// is kept for as long as it rests here.
private struct TakeRangeCursorTracker: NSViewRepresentable {
    func makeNSView(context: Context) -> TrackerView { TrackerView() }
    func updateNSView(_ nsView: TrackerView, context: Context) {}

    static func dismantleNSView(_ nsView: TrackerView, coordinator: ()) { nsView.stopHolding() }

    final class TrackerView: NSView {
        private var observer: CFRunLoopObserver?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                owner: self
            ))
        }

        override func mouseEntered(with event: NSEvent) { hold() }
        override func mouseMoved(with event: NSEvent) { hold() }

        /// Only in the default mode: menus and drags show their own pointers.
        private func hold() {
            guard observer == nil else { return keepPointer() }
            let new = CFRunLoopObserverCreateWithHandler(
                nil, CFRunLoopActivity.beforeWaiting.rawValue, true, .max
            ) { [weak self] observer, _ in
                MainActor.assumeIsolated {
                    if let self { self.keepPointer() } else { CFRunLoopObserverInvalidate(observer) }
                }
            }
            observer = new
            CFRunLoopAddObserver(CFRunLoopGetMain(), new, .defaultMode)
            keepPointer()
        }

        func stopHolding() {
            if let observer { CFRunLoopObserverInvalidate(observer) }
            observer = nil
        }

        private func keepPointer() {
            guard let window else { return stopHolding() }
            let place = window.mouseLocationOutsideOfEventStream
            // The visible rect alone can reach past the view's own bounds.
            guard bounds.intersection(visibleRect).contains(convert(place, from: nil)) else {
                stopHolding()
                // Unless the new place has set its own: the hand in the
                // take's upper half, else the arrow.
                if NSCursor.current == .iBeam {
                    let area = convert(bounds, to: nil)
                    let isAbove = place.y >= area.maxY && place.y < area.maxY + area.height
                        && place.x >= area.minX && place.x <= area.maxX
                    (isAbove ? NSCursor.openHand : .arrow).set()
                }
                return
            }
            guard NSCursor.current != .iBeam, NSEvent.pressedMouseButtons == 0 else { return }
            // Not under another window, such as a plug-in's.
            let top = NSWindow.windowNumber(at: window.convertPoint(toScreen: place), belowWindowWithWindowNumber: 0)
            if top == window.windowNumber { NSCursor.iBeam.set() }
        }
    }
}

private extension View {
    func hoverCursor(_ cursor: HandleCursor) -> some View {
        modifier(HoverCursor(cursor: cursor))
    }
}
