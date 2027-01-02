import AppKit
import SwiftUI

/// The chord track's row under the ruler: a header and the lane. Fixed
/// height, outside the tracks' vertical scroll view, scrolled sideways with
/// the timeline.
struct ChordTrackLane: View {
    @ObservedObject var chordTrack: ChordTrack
    @ObservedObject var scroll: TimelineScrollPosition
    let projectState: ProjectState
    let clock: TransportClock
    let playheadColor: Color
    let timelineWidth: CGFloat
    let laneWidth: CGFloat
    /// Values the drawing depends on, passed so the lane redraws with them.
    let pixelsPerSecond: CGFloat
    let tempoMap: TempoMap
    let snapToGrid: Bool

    var body: some View {
        let height = ChordTrack.laneHeight
        HStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "music.quarternote.3")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(ChordLaneCanvas.boxColor.swiftUI)
                Text("CHORD")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.white.opacity(0.85))
                Spacer()
            }
            .padding(.horizontal, 10)
            .frame(width: ArrangerLayout.headerColumnWidth, height: height, alignment: .leading)
            .background(Color(red: 0.15, green: 0.16, blue: 0.18))
            .background(LaneMenuMonitor { _ in
                let menu = NSMenu()
                menu.addItem(ClosureMenuItem(String(localized: "Hide Chord Track"), symbol: "eye.slash", enabled: true) {
                    projectState.hideChordTrack()
                })
                return menu
            })
            .help("Chord track: double-click the lane to add a chord, double-click a chord to type its name.")
            .zIndex(1)

            ZStack(alignment: .topLeading) {
                ChordLaneCanvasView(
                    chordTrack: chordTrack,
                    chords: chordTrack.chords,
                    selectedIDs: chordTrack.selectedIDs,
                    editingID: chordTrack.editingID,
                    projectState: projectState,
                    scrollOffset: scroll.trackOffset ?? CGFloat(scroll.time) * pixelsPerSecond,
                    pixelsPerSecond: pixelsPerSecond,
                    tempoMap: tempoMap,
                    snapToGrid: snapToGrid
                )
                .frame(width: laneWidth, height: height)

                PlayheadLine(clock: clock, color: playheadColor, pixelsPerSecond: pixelsPerSecond, height: height)
                    .frame(width: timelineWidth, height: height, alignment: .topLeading)
                    .offset(x: -(scroll.trackOffset ?? CGFloat(scroll.time) * pixelsPerSecond))
                    .frame(width: laneWidth, height: height, alignment: .leading)
                    .clipped()
                    .allowsHitTesting(false)
            }
            .frame(width: laneWidth, height: height, alignment: .leading)
            .clipped()
        }
        .frame(height: height)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.white.opacity(0.18)).frame(height: 1).allowsHitTesting(false)
        }
    }
}

private extension NSColor {
    var swiftUI: Color { Color(nsColor: self) }
}

struct ChordLaneCanvasView: NSViewRepresentable {
    let chordTrack: ChordTrack
    /// Passed as values so SwiftUI sees a change and calls updateNSView
    /// (the ChordTrack reference alone stays equal when its chords change,
    /// e.g. through external control).
    let chords: [ChordEvent]
    let selectedIDs: Set<UUID>
    let editingID: UUID?
    let projectState: ProjectState
    let scrollOffset: CGFloat
    let pixelsPerSecond: CGFloat
    let tempoMap: TempoMap
    let snapToGrid: Bool

    func makeNSView(context: Context) -> ChordLaneCanvas {
        let view = ChordLaneCanvas()
        view.projectState = projectState
        view.chordTrack = chordTrack
        return view
    }

    func updateNSView(_ view: ChordLaneCanvas, context: Context) {
        view.projectState = projectState
        view.chordTrack = chordTrack
        view.scrollOffset = scrollOffset
        view.scale = .seconds(pixelsPerSecond)
        view.tempoMap = tempoMap
        view.chordsChanged()
    }
}

/// The chord track's row over the piano roll's ruler: the same chords, edited
/// the same way, on the piano roll's own time scale. The roll's canvas
/// scrolls it along (`PianoRollController.chordLane`).
struct PianoRollChordLane: View {
    @ObservedObject var chordTrack: ChordTrack
    @ObservedObject var controller: PianoRollController
    /// The drum kit decides how wide the keys are.
    @ObservedObject var track: AudioTrack
    let projectState: ProjectState
    /// Passed so the row is drawn again with them.
    let tempoMap: TempoMap

    var body: some View {
        HStack(spacing: 0) {
            Text("CHORD")
                .font(.system(size: 9, weight: .bold))
                .foregroundColor(.white.opacity(0.85))
                .frame(width: controller.drumKit == nil ? PianoRollCanvas.keyboardWidth : PianoRollCanvas.drumKeyWidth,
                       height: ChordTrack.laneHeight)
                .background(LaneMenuMonitor { _ in
                    let menu = NSMenu()
                    menu.addItem(hideItem(controller))
                    return menu
                })
                .help("Chord track: double-click the lane to add a chord, double-click a chord to type its name.")
            PianoRollChordCanvasView(chordTrack: chordTrack, chords: chordTrack.chords, selectedIDs: chordTrack.selectedIDs,
                                     controller: controller, pixelsPerTick: controller.pixelsPerTick,
                                     projectState: projectState, tempoMap: tempoMap)
        }
        .frame(height: ChordTrack.laneHeight)
        .background(Color(red: 0.15, green: 0.16, blue: 0.18))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.white.opacity(0.18)).frame(height: 1).allowsHitTesting(false)
        }
    }
}

/// Hides the row over the piano roll only.
@MainActor private func hideItem(_ controller: PianoRollController) -> NSMenuItem {
    ClosureMenuItem(String(localized: "Hide Chord Track"), symbol: "eye.slash", enabled: true) {
        controller.showsChordLane = false
    }
}

private struct PianoRollChordCanvasView: NSViewRepresentable {
    let chordTrack: ChordTrack
    let chords: [ChordEvent]
    let selectedIDs: Set<UUID>
    let controller: PianoRollController
    let pixelsPerTick: Double
    let projectState: ProjectState
    let tempoMap: TempoMap

    func makeNSView(context: Context) -> ChordLaneCanvas {
        let view = ChordLaneCanvas()
        // Chords scrolled off must not show over the header.
        view.clipsToBounds = true
        view.hideItem = { [weak controller] in controller.map(hideItem) }
        controller.chordLane = view
        return view
    }

    func updateNSView(_ view: ChordLaneCanvas, context: Context) {
        view.projectState = projectState
        view.chordTrack = chordTrack
        view.tempoMap = tempoMap
        view.show(scrollTick: controller.scrollTick, pixelsPerTick: pixelsPerTick)
        view.chordsChanged()
    }
}

/// Draws the chord boxes and handles the mouse: click selects, drag moves,
/// the edges change the length, a double-click on empty space adds a chord
/// and on a chord edits its name; right-click for a menu.
final class ChordLaneCanvas: NSView, NSTextFieldDelegate {
    static let boxColor = NSColor(red: 0.62, green: 0.45, blue: 0.95, alpha: 1)
    private static let edgeWidth: CGFloat = 6

    weak var projectState: ProjectState?
    weak var chordTrack: ChordTrack?
    var scrollOffset: CGFloat = 0
    /// The track view's time scale, or the piano roll's.
    enum Scale: Equatable {
        case seconds(CGFloat)
        case ticks(CGFloat)
    }
    var scale = Scale.seconds(80)
    var tempoMap = TempoMap()
    /// The menu's last item when it is not the track view's.
    var hideItem: (() -> NSMenuItem?)?
    /// Takes the wheel over the lane (the piano roll's canvas).
    weak var wheelTarget: NSView?
    /// The playhead, where the lane draws it itself.
    private var playhead: (x: CGFloat, color: NSColor)?
    /// Every chord lane on screen: they show the same chords, so a click in
    /// one is not outside the other.
    private static let lanes = NSHashTable<ChordLaneCanvas>.weakObjects()

    private enum DragMode { case move, resizeStart, resizeEnd }
    private struct Drag {
        let mode: DragMode
        let original: ChordEvent
        let startX: CGFloat
        var changed = false
    }
    private var drag: Drag?
    private var nameField: NSTextField?
    private var mouseMonitor: Any?

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    deinit {
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            self.mouseMonitor = nil
        }
        Self.lanes.remove(self)
        guard window != nil else { return }
        Self.lanes.add(self)
        // A click anywhere else drops the chord selection, so Delete then
        // acts on clips again.
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, let window = self.window, event.window === window, !ClipStretcher.isRunning else { return event }
            let point = self.convert(event.locationInWindow, from: nil)
            if !self.bounds.contains(point) {
                onMainThread {
                    let isInOtherLane = Self.lanes.allObjects.contains {
                        $0 !== self && $0.window === window
                            && $0.visibleRect.contains($0.convert(event.locationInWindow, from: nil))
                    }
                    if !isInOtherLane, let chordTrack = self.chordTrack, !chordTrack.selectedIDs.isEmpty {
                        chordTrack.selectedIDs = []
                    }
                    if self.nameField != nil { self.commitName() }
                }
            }
            return event
        }
    }

    func chordsChanged() {
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
        if let field = nameField {
            if let pending = pendingChord {
                field.frame = fieldFrame(for: pending)
            } else if let id = chordTrack?.editingID, let chord = chordTrack?.chord(withID: id) {
                field.frame = fieldFrame(for: chord)
            }
        }
    }

    // MARK: Over the piano roll

    func show(scrollTick: Double, pixelsPerTick: Double) {
        let scale = Scale.ticks(CGFloat(pixelsPerTick))
        let offset = CGFloat(scrollTick * pixelsPerTick)
        guard scale != self.scale || offset != scrollOffset else { return }
        self.scale = scale
        scrollOffset = offset
        chordsChanged()
    }

    func showPlayhead(atTick tick: Int, color: NSColor) {
        guard case .ticks(let pixelsPerTick) = scale else { return }
        let x = CGFloat(tick) * pixelsPerTick - scrollOffset
        if let playhead, abs(playhead.x - x) < 0.5, playhead.color == color { return }
        for lineX in [playhead?.x, x].compactMap({ $0 }) {
            setNeedsDisplay(NSRect(x: lineX - 1, y: 0, width: 3, height: bounds.height))
        }
        playhead = (x, color)
    }

    override func scrollWheel(with event: NSEvent) {
        if let wheelTarget { wheelTarget.scrollWheel(with: event) } else { super.scrollWheel(with: event) }
    }

    override func rightMouseDown(with event: NSEvent) {
        // Over the piano roll the menu is shown here: the bottom panel's own
        // must not open.
        if hideItem != nil, let menu = menu(for: event) {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        } else {
            super.rightMouseDown(with: event)
        }
    }

    // MARK: Geometry

    private func x(ofBeat beat: Double) -> CGFloat {
        switch scale {
        case .seconds(let pixels): return CGFloat(tempoMap.seconds(atBeat: beat)) * pixels - scrollOffset
        case .ticks(let pixels): return CGFloat(beat * Double(MIDITiming.ticksPerBeat)) * pixels - scrollOffset
        }
    }

    private func beat(atX x: CGFloat) -> Double {
        switch scale {
        case .seconds(let pixels): return tempoMap.beat(atSeconds: Double((x + scrollOffset) / pixels))
        case .ticks(let pixels): return Double((x + scrollOffset) / pixels) / Double(MIDITiming.ticksPerBeat)
        }
    }

    private var pixelsPerUnit: CGFloat {
        switch scale {
        case .seconds(let pixels), .ticks(let pixels): return pixels
        }
    }

    private func rect(of chord: ChordEvent) -> NSRect {
        let x0 = x(ofBeat: chord.startBeat)
        let x1 = x(ofBeat: chord.endBeat)
        return NSRect(x: x0, y: 2, width: max(1, x1 - x0), height: bounds.height - 4)
    }

    private func chord(at point: NSPoint) -> ChordEvent? {
        chordTrack?.chords.first { rect(of: $0).insetBy(dx: -1, dy: -2).contains(point) }
    }

    private func dragMode(for chord: ChordEvent, at point: NSPoint) -> DragMode {
        let box = rect(of: chord)
        let edge = min(Self.edgeWidth, box.width / 3)
        if point.x <= box.minX + edge { return .resizeStart }
        if point.x >= box.maxX - edge { return .resizeEnd }
        return .move
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        NSColor(red: 0.10, green: 0.10, blue: 0.13, alpha: 1).setFill()
        bounds.fill()

        // Bar lines.
        if pixelsPerUnit > 0 {
            NSColor.white.withAlphaComponent(0.08).setFill()
            var bar = tempoMap.bar(atTick: Int(saturating: max(0, beat(atX: 0)) * Double(MIDITiming.ticksPerBeat)))
            while true {
                let lineX = x(ofBeat: Double(bar.startTick) / Double(MIDITiming.ticksPerBeat))
                if lineX > bounds.maxX { break }
                if lineX >= 0 { NSRect(x: lineX, y: 0, width: 1, height: bounds.height).fill() }
                bar = tempoMap.bar(bar.index + 1)
            }
        }

        defer {
            if let playhead {
                playhead.color.setFill()
                NSRect(x: playhead.x, y: 0, width: 1, height: bounds.height).fill()
            }
        }
        guard let chordTrack else { return }
        let selected = chordTrack.selectedIDs
        for chord in chordTrack.chords {
            let box = rect(of: chord)
            guard box.maxX >= dirtyRect.minX, box.minX <= dirtyRect.maxX else { continue }
            let isSelected = selected.contains(chord.id)
            let path = NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3)
            Self.boxColor.withAlphaComponent(isSelected ? 0.85 : 0.55).setFill()
            path.fill()
            (isSelected ? NSColor.white : Self.boxColor.highlight(withLevel: 0.3) ?? Self.boxColor).setStroke()
            path.lineWidth = isSelected ? 1.5 : 1
            path.stroke()

            guard nameField == nil || chordTrack.editingID != chord.id, !chord.name.isEmpty, box.width > 8 else { continue }
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12, weight: .bold),
                .foregroundColor: NSColor.white,
            ]
            let text = NSAttributedString(string: chord.name, attributes: attributes)
            let size = text.size()
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: box.insetBy(dx: 3, dy: 0)).addClip()
            // Kept in view while the start of a long chord is scrolled off.
            let textX = max(box.minX + 5, min(5, box.maxX - size.width - 5))
            text.draw(at: NSPoint(x: textX, y: box.midY - size.height / 2))
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    override func resetCursorRects() {
        guard let chordTrack else { return }
        for chord in chordTrack.chords {
            let box = rect(of: chord)
            guard box.maxX >= 0, box.minX <= bounds.maxX else { continue }
            let edge = min(Self.edgeWidth, box.width / 3)
            addCursorRect(NSRect(x: box.minX, y: 0, width: edge, height: bounds.height), cursor: .resizeLeftRight)
            addCursorRect(NSRect(x: box.maxX - edge, y: 0, width: edge, height: bounds.height), cursor: .resizeLeftRight)
        }
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        guard let projectState, let chordTrack else { return }
        if nameField != nil { commitName() }
        let point = convert(event.locationInWindow, from: nil)
        let hit = chord(at: point)

        if event.clickCount == 2 {
            if let hit {
                startEditing(hit.id)
            } else {
                startNewChord(atBeat: beat(atX: point.x))
            }
            return
        }

        guard let hit else {
            chordTrack.selectedIDs = []
            return
        }
        // Delete and the other edit keys then mean the chords, not clips.
        projectState.clearSelection()
        if event.modifierFlags.contains(.shift) || event.modifierFlags.contains(.command) {
            if chordTrack.selectedIDs.contains(hit.id) {
                chordTrack.selectedIDs.remove(hit.id)
            } else {
                chordTrack.selectedIDs.insert(hit.id)
            }
            return
        }
        if !chordTrack.selectedIDs.contains(hit.id) || chordTrack.selectedIDs.count > 1 {
            chordTrack.selectedIDs = [hit.id]
        }
        drag = Drag(mode: dragMode(for: hit, at: point), original: hit, startX: point.x)
    }

    override func mouseDragged(with event: NSEvent) {
        guard var drag, let projectState, let chordTrack else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard drag.changed || abs(point.x - drag.startX) >= 2 else { return }
        if !drag.changed {
            drag.changed = true
            projectState.beginClipEdit()
        }
        self.drag = drag

        let original = drag.original
        // The dragged edge follows the pointer, whatever the tempo there.
        let moved = point.x - drag.startX
        let gap = chordTrack.gap(around: original.startBeat + original.lengthBeats / 2, excluding: original.id)
        let minimum = min(projectState.chordMinimumLength(atBeat: original.startBeat), original.lengthBeats)
        var chord = original
        switch drag.mode {
        case .move:
            var start = projectState.snappedChordBeat(beat(atX: x(ofBeat: original.startBeat) + moved))
            start = min(max(start, gap.start), gap.end - original.lengthBeats)
            chord.startBeat = max(0, start)
        case .resizeStart:
            var start = projectState.snappedChordBeat(beat(atX: x(ofBeat: original.startBeat) + moved))
            start = min(max(start, gap.start), original.endBeat - minimum)
            chord.startBeat = max(0, start)
            chord.lengthBeats = original.endBeat - chord.startBeat
        case .resizeEnd:
            var end = projectState.snappedChordBeat(beat(atX: x(ofBeat: original.endBeat) + moved))
            end = max(min(end, gap.end), original.startBeat + minimum)
            chord.lengthBeats = end - original.startBeat
        }
        chordTrack.replace(chord)
    }

    override func mouseUp(with event: NSEvent) {
        if drag?.changed == true { projectState?.endClipEdit() }
        drag = nil
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let projectState, let chordTrack else { return nil }
        if nameField != nil { commitName() }
        let point = convert(event.locationInWindow, from: nil)
        let menu = NSMenu()
        if let hit = chord(at: point) {
            if !chordTrack.selectedIDs.contains(hit.id) {
                projectState.clearSelection()
                chordTrack.selectedIDs = [hit.id]
            }
            menu.addItem(ClosureMenuItem(String(localized: "Edit Chord Name"), symbol: "pencil", enabled: true) { [weak self] in
                self?.startEditing(hit.id)
            })
            let ids = chordTrack.selectedIDs
            menu.addItem(ClosureMenuItem(String(localized: "Delete Chord"), symbol: "trash", enabled: true) {
                projectState.deleteChords(ids: ids)
            })
        } else {
            let beat = beat(atX: point.x)
            menu.addItem(ClosureMenuItem(String(localized: "Add Chord"), symbol: "plus", enabled: projectState.chordSlot(atBeat: beat) != nil) { [weak self] in
                self?.startNewChord(atBeat: beat)
            })
        }
        menu.addItem(.separator())
        menu.addItem(hideItem?() ?? ClosureMenuItem(String(localized: "Hide Chord Track"), symbol: "eye.slash", enabled: true) {
            projectState.hideChordTrack()
        })
        return menu
    }

    // MARK: Name editing

    /// A chord not added yet: it is added when its name is entered.
    private var pendingChord: ChordEvent?

    private func startNewChord(atBeat beat: Double) {
        guard let projectState, let slot = projectState.chordSlot(atBeat: beat) else { return }
        let chord = ChordEvent(startBeat: slot.start, lengthBeats: slot.length, name: "")
        pendingChord = chord
        chordTrack?.selectedIDs = []
        projectState.clearSelection()
        showField(for: chord)
    }

    private func fieldFrame(for chord: ChordEvent) -> NSRect {
        let box = rect(of: chord)
        return NSRect(x: box.minX + 2, y: box.minY + 1, width: max(60, box.width - 4), height: box.height - 2)
    }

    private func startEditing(_ id: UUID) {
        guard let chordTrack, let chord = chordTrack.chord(withID: id) else { return }
        pendingChord = nil
        chordTrack.editingID = id
        showField(for: chord)
    }

    private func showField(for chord: ChordEvent) {
        nameField?.removeFromSuperview()
        let field = NSTextField(frame: fieldFrame(for: chord))
        field.stringValue = chord.name
        field.font = .systemFont(ofSize: 12, weight: .bold)
        field.focusRingType = .none
        field.isBordered = true
        field.backgroundColor = NSColor(white: 0.1, alpha: 1)
        field.textColor = .white
        field.delegate = self
        field.placeholderString = "C, Am7, G/B…"
        addSubview(field)
        nameField = field
        window?.makeFirstResponder(field)
        needsDisplay = true
    }

    private func commitName() {
        guard let field = nameField else { return }
        nameField = nil
        field.delegate = nil
        field.removeFromSuperview()
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        defer { needsDisplay = true }
        guard let projectState, let chordTrack else { return }
        if let pending = pendingChord {
            pendingChord = nil
            // Nothing typed: no chord.
            if !name.isEmpty, let created = projectState.addChord(atBeat: pending.startBeat, name: name) {
                chordTrack.selectedIDs = [created.id]
            }
            return
        }
        guard let id = chordTrack.editingID else { return }
        chordTrack.editingID = nil
        // An empty name keeps the old one.
        if !name.isEmpty { projectState.renameChord(id: id, to: name) }
    }

    private func cancelName() {
        guard let field = nameField else { return }
        nameField = nil
        field.delegate = nil
        field.removeFromSuperview()
        pendingChord = nil
        chordTrack?.editingID = nil
        needsDisplay = true
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) || selector == #selector(NSResponder.insertTab(_:)) {
            commitName()
            window?.makeFirstResponder(nil)
            return true
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            cancelName()
            window?.makeFirstResponder(nil)
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        commitName()
    }
}
