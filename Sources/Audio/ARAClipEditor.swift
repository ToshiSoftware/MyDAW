import AppKit

private struct ARAPlace: Equatable {
    var recordedStart, recordedDuration, start, duration: Double
}

@_silgen_name("MyDAWARASetTransport") private func araSetTransport(_ play: @convention(c) () -> Void, _ stop: @convention(c) () -> Void, _ locate: @convention(c) (Double) -> Void)
@_silgen_name("MyDAWARATakeChange") private func araTakeChange(_ modification: OpaquePointer) -> Int32
@_silgen_name("MyDAWARAIsUnedited") private func araIsUnedited(_ modification: OpaquePointer) -> Int32
@_silgen_name("MyDAWARASetSong")
private func araSetSong(
    _ document: OpaquePointer, _ times: UnsafePointer<Double>, _ quarters: UnsafePointer<Double>, _ tempoCount: Int32,
    _ barQuarters: UnsafePointer<Double>, _ numerators: UnsafePointer<Int32>, _ denominators: UnsafePointer<Int32>, _ barCount: Int32)
@_silgen_name("MyDAWARAAddTrack") private func araAddTrack(_ document: OpaquePointer, _ name: UnsafePointer<CChar>) -> OpaquePointer?
@_silgen_name("MyDAWARARemoveTrack") private func araRemoveTrack(_ track: OpaquePointer)
@_silgen_name("MyDAWARAPlaceRegion")
private func araPlaceRegion(
    _ region: OpaquePointer?, _ modification: OpaquePointer, _ track: OpaquePointer,
    _ place: UnsafePointer<Double>, _ name: UnsafePointer<CChar>) -> OpaquePointer?
@_silgen_name("MyDAWARAOpenEditor") private func araOpenEditor(_ document: OpaquePointer, _ sampleRate: Double) -> OpaquePointer?
@_silgen_name("MyDAWARAEditorView") private func araEditorView(_ editor: OpaquePointer) -> UnsafeMutableRawPointer?
@_silgen_name("MyDAWARAEditorShow") private func araEditorShow(_ editor: OpaquePointer, _ track: OpaquePointer?, _ region: OpaquePointer?)
@_silgen_name("MyDAWARACloseEditor") private func araCloseEditor(_ editor: OpaquePointer)

/// Knows when the plug-in is in the middle of a click or drag: it then runs
/// an event loop of its own, and the timers with it.
private final class ARAWindow: NSWindow {
    private(set) var isHandlingEvent = false
    /// Clicks and keys so far.
    private(set) var actions = 0

    override func sendEvent(_ event: NSEvent) {
        let wasHandling = isHandlingEvent
        isHandlingEvent = true
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown: actions += 1
        default: break
        }
        defer { isHandlingEvent = wasHandling }
        super.sendEvent(event)
    }

    /// Undo and Redo are MyDAW's: Melodyne takes their keys and does nothing.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if event.charactersIgnoringModifiers?.lowercased() == "z", flags.subtracting(.shift) == .command,
           NSApp.mainMenu?.performKeyEquivalent(with: event) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// The window of an ARA plug-in, showing the clips of one track it edits.
/// What is changed there is taken over by the clip at once, as an undo step;
/// what changes in the song is passed on to the plug-in.
@MainActor
final class ARAClipEditor: NSObject, NSWindowDelegate {
    static let shared = ARAClipEditor()

    /// A clip as the plug-in has it.
    private final class Shown {
        let modification: OpaquePointer
        let recording: URL
        var region: OpaquePointer?
        var place: ARAPlace?
        /// The plug-in's state without any edits.
        var blank: ClipARAEdit?
        /// The edits it has now.
        var edit: ClipARAEdit?
        /// The user's actions in the window when it was given those.
        var actions = 0
        init(_ modification: OpaquePointer, recording: URL) {
            self.modification = modification
            self.recording = recording
        }
    }

    private weak var project: ProjectState?
    private var document: ARADocument?
    private(set) var window: NSWindow?
    private var isHandlingEvent: Bool { (window as? ARAWindow)?.isHandlingEvent ?? false }
    private var actions: Int { (window as? ARAWindow)?.actions ?? 0 }
    private var editor: OpaquePointer?
    private var track: (id: UUID, pointer: OpaquePointer)?
    private var opened: UUID?
    private var shown: [UUID: Shown] = [:]
    /// Selected in the window once it is ready.
    private var isSelectionDue = false
    private var song: TempoMap?
    private var timer: Timer?
    private var isTicking = false
    private var sizeObserver: NSObjectProtocol?

    var isOpen: Bool { editor != nil }

    /// Opens the clip, in the window that is already there for another one.
    func open(_ clip: AudioClip, on track: AudioTrack, plugin: ARAPlugin, in project: ProjectState) throws {
        if document?.plugin != plugin || document?.isBroken == true { close() }
        let document = try ARAClipHost.editableDocument(for: plugin)
        self.project = project
        self.document = document
        do {
            if self.track?.id != track.id { removeTrack() }
            if self.track == nil {
                guard let pointer = araAddTrack(document.pointer, track.name) else { throw ARAClipError.failed(plugin.name) }
                self.track = (track.id, pointer)
            }
            opened = clip.id
            passSong()
            try document.prepare(clip.recordingURL, in: project.araFolder)
            if editor == nil {
                Self.connectTransport()
                guard let editor = araOpenEditor(document.pointer, project.audioEngine.hardwareSampleRate),
                      let view = araEditorView(editor) else { throw ARAClipError.notAvailable(plugin.name) }
                self.editor = editor
                ARAWatchdog.shared.noteEditor(isOpen: true)
                showWindow(Unmanaged<NSView>.fromOpaque(view).takeUnretainedValue(), title: plugin.name)
            }
            isSelectionDue = true
            update()
            guard !document.isBroken else { throw ARAClipError.failed(plugin.name) }
        } catch {
            close()
            throw error
        }
        window?.makeKeyAndOrderFront(nil)
        guard timer == nil else { return }
        // In common modes: also while a menu is open or something is dragged.
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// The edits stay in the clips.
    func close() {
        timer?.invalidate()
        timer = nil
        if let document, !document.isBroken { takeOverChanges() }
        project?.audioEngine.setARAPreview(nil, trackID: nil)
        if let window {
            if let sizeObserver { NotificationCenter.default.removeObserver(sizeObserver) }
            sizeObserver = nil
            window.orderOut(nil)
            window.contentView = NSView()
        }
        removeTrack()
        if let editor { araCloseEditor(editor) }
        editor = nil
        ARAWatchdog.shared.noteEditor(isOpen: false)
        document = nil
        opened = nil
        song = nil
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        close()
        return false
    }

    // MARK: Keeping both sides the same

    private func tick() {
        // Writing a clip's sound runs the run loop, and this timer with it.
        guard !isTicking, !isHandlingEvent, let project, let document else { return }
        isTicking = true
        defer { isTicking = false }
        guard !document.isBroken else {
            let name = document.plugin.name
            close()
            project.presentLater(ARAClipError.stopped(name).localizedDescription)
            return
        }
        guard project.isProjectOpen, project.canEditWithARA, clips().contains(where: { $0.id == opened }) else { return close() }
        document.poll()
        // Not within another edit, such as a clip being dragged.
        guard !project.isEditingClips, !ClipStretcher.isRunning else { return }
        takeOverChanges()
        guard editor != nil else { return }
        update()
    }

    /// The opened clip and the others of its track the plug-in has edited.
    private func clips() -> [AudioClip] {
        guard let project, let document, let track, let source = project.tracks.first(where: { $0.id == track.id }) else { return [] }
        return source.clips.filter { $0.id == opened || $0.tempo?.ara?.plugin == document.plugin.id }
    }

    /// From the window to the clips.
    private func takeOverChanges() {
        guard let project, let document, !project.isEditingClips, !ClipStretcher.isRunning else { return }
        for clip in clips() {
            // A plug-in also reports, a while later, what was restored: only
            // what follows an action in its window is a change.
            guard let item = shown[clip.id], item.blank != nil, araTakeChange(item.modification) != 0, item.actions != actions,
                  let state = document.edit(of: item.modification) else { continue }
            let edit = araIsUnedited(item.modification) != 0 ? nil : state
            guard edit != item.edit else { continue }
            item.edit = edit
            // Put back by `update` when the sound could not be made.
            project.setARAEdit(edit, of: [clip])
        }
    }

    /// From the song to the window.
    private func update() {
        guard let project, let document, let track else { return }
        passSong()
        let clips = clips()
        for (id, item) in shown where !clips.contains(where: { $0.id == id && $0.recordingURL == item.recording }) {
            document.remove(item.modification)
            shown[id] = nil
        }
        for clip in clips where !document.isBroken {
            let url = clip.recordingURL
            if shown[clip.id] == nil {
                // Without its recording or its edits a clip cannot be shown.
                guard (try? document.prepare(url, in: project.araFolder)) != nil, let modification = document.addModification(of: url) else { continue }
                shown[clip.id] = Shown(modification, recording: url)
            }
            guard let item = shown[clip.id] else { continue }
            let place = Self.place(of: clip, recordedTempo: project.recordedTempo(of: clip, at: project.tempoMap))
            if place != item.place {
                let values = [place.recordedStart, place.recordedDuration, place.start, place.duration]
                item.region = araPlaceRegion(item.region, item.modification, track.pointer, values, url.lastPathComponent)
                item.place = place
            }
            // Edits can only be restored once the recording is analysed.
            guard document.progress(of: url) >= 1 else { continue }
            if item.blank == nil {
                document.saveAnalysis(of: url, in: project.araFolder)
                item.blank = document.edit(of: item.modification)
                item.actions = actions
            }
            let edit = clip.tempo?.ara?.plugin == document.plugin.id ? clip.tempo?.ara : nil
            if edit != item.edit, let wanted = edit ?? item.blank {
                document.restore(wanted, to: item.modification)
                item.edit = edit
                item.actions = actions
            }
        }
        if let editor {
            if isSelectionDue, let opened, let region = shown[opened]?.region {
                araEditorShow(editor, track.pointer, region)
                isSelectionDue = false
            }
            // A take is heard through its track.
            let source = project.tracks.first { $0.id == track.id }
            project.audioEngine.setARAPreview(editor, trackID: source.flatMap { project.parentTrack(ofTake: $0)?.id } ?? track.id)
        }
    }

    /// Takes the present track and its clips away.
    private func removeTrack() {
        if let editor { araEditorShow(editor, nil, nil) }
        if let document { shown.values.forEach { document.remove($0.modification) } }
        shown = [:]
        if let track { araRemoveTrack(track.pointer) }
        track = nil
    }

    private static func place(of clip: AudioClip, recordedTempo: ClipTempo) -> ARAPlace {
        let tempo = clip.tempo ?? recordedTempo
        let recorded = TempoMap(tempos: tempo.tempos, meters: [])
        func recordingTime(_ time: Double) -> Double { recorded.seconds(atTick: tempo.contentTick(atFileTime: time)) - tempo.origin }
        let start = max(0, recordingTime(clip.sourceStartTime))
        let duration = recordingTime(clip.sourceStartTime + clip.duration) - start
        // Rounding is no stretching.
        return ARAPlace(
            recordedStart: start, recordedDuration: abs(duration - clip.duration) < 0.001 ? clip.duration : max(0.001, duration),
            start: clip.startTime, duration: clip.duration)
    }

    private func passSong() {
        guard let project, let document, project.tempoMap != song else { return }
        let map = project.tempoMap
        song = map
        // Time runs straight between the points: more of them where the
        // tempo changes gradually.
        var ticks = Set(map.tempos.map { Double($0.tick) })
        for (point, next) in zip(map.tempos, map.tempos.dropFirst()) where point.isGradual {
            let steps = min(256, max(1, (next.tick - point.tick) / MIDITiming.ticksPerBeat))
            for step in 1..<max(2, steps) { ticks.insert(Double(point.tick) + Double(next.tick - point.tick) * Double(step) / Double(steps)) }
        }
        ticks.insert(0)
        ticks.insert(Double((map.tempos.last?.tick ?? 0) + MIDITiming.ticksPerBeat * 4))
        let sorted = ticks.sorted(), beat = Double(MIDITiming.ticksPerBeat)
        let meters = map.meters
        araSetSong(
            document.pointer, sorted.map { map.seconds(atTick: $0) }, sorted.map { $0 / beat }, Int32(sorted.count),
            meters.map { Double(map.bar($0.bar).startTick) / beat }, meters.map { Int32($0.meter.beatsPerBar) },
            meters.map { Int32($0.meter.beatUnit) }, Int32(meters.count))
    }

    // MARK: The window

    private func showWindow(_ view: NSView, title: String) {
        let window = self.window ?? makeWindow()
        window.title = title
        let size = view.frame.size
        window.contentView = view
        window.setContentSize(size)
        view.postsFrameChangedNotifications = true
        // Some plug-ins change their size on their own.
        sizeObserver = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: view, queue: .main) { [weak window, weak view] _ in
            onMainThread {
                guard let window, let view, window.contentView === view, window.contentLayoutRect.size != view.frame.size else { return }
                window.setContentSize(view.frame.size)
            }
        }
    }

    private func makeWindow() -> NSWindow {
        let window = ARAWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 600),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.identifier = AudioEngineManager.pluginWindowIdentifier
        window.level = NSApp.isActive ? .floating : .normal
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.center()
        self.window = window
        return window
    }

    // MARK: The plug-in's transport buttons

    private static func connectTransport() {
        araSetTransport(
            { DispatchQueue.main.async { MainActor.assumeIsolated { ARAClipEditor.shared.setPlaying(true) } } },
            { DispatchQueue.main.async { MainActor.assumeIsolated { ARAClipEditor.shared.setPlaying(false) } } },
            { time in DispatchQueue.main.async { MainActor.assumeIsolated { ARAClipEditor.shared.locate(time) } } })
    }

    private func setPlaying(_ plays: Bool) {
        guard let project, project.canEditWithARA else { return }
        let engine = project.audioEngine
        guard plays != (engine.isPlaying || engine.isStartingPlayback) else { return }
        project.toggleTransport(recordArmedTracks: false)
    }

    private func locate(_ time: Double) {
        guard let project, project.canEditWithARA, time.isFinite else { return }
        let engine = project.audioEngine
        if engine.isPlaying || engine.isStartingPlayback {
            engine.seek(to: time, tracks: project.tracks, fxChannels: project.fxChannels)
        } else {
            engine.rewind(tracks: project.tracks, to: time)
        }
    }
}
