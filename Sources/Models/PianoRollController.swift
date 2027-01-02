import AppKit
import Combine

/// The piano roll's state and its note edits. It edits one MIDI clip, found
/// by ID each time (an undo replaces the clip objects). Positions given to
/// and taken from it are timeline ticks; notes keep content ticks.
@MainActor
public final class PianoRollController: ObservableObject {
    public enum Tool: String, CaseIterable, Identifiable {
        case arrow, pencil, eraser
        public var id: String { rawValue }
    }

    /// What the lane under the notes shows and edits (its tabs).
    public enum Lane: Hashable, Identifiable {
        case velocity, pitchBend, aftertouch
        /// A control change, by number.
        case control(UInt8)

        /// As saved in the settings.
        public var id: String {
            switch self {
            case .velocity: return "velocity"
            case .pitchBend: return "pitchBend"
            case .aftertouch: return "aftertouch"
            case .control(let number): return "cc\(number)"
            }
        }

        /// Every lane there is, in the order of the tabs.
        public static let all: [Lane] = [.velocity, .pitchBend, .control(1), .aftertouch, .control(64)]
            + [2, 4, 5, 6, 7, 8, 10, 11, 12, 13, 33, 34, 36, 37, 38, 39, 40, 42, 43, 44, 45, 65, 66, 67, 68, 69, 84]
                .map { Lane.control($0) }
        /// The tabs shown until the user chooses others.
        public static let defaults: Set<Lane> = [.velocity, .pitchBend, .control(1), .aftertouch, .control(64)]
    }

    @Published public private(set) var trackID: UUID?
    /// The canvas's horizontal scroll, for the scroll bar under it (not
    /// published here, so scrolling does not rebuild the whole piano roll).
    let scrollPosition = PanelScrollPosition()
    /// The rows' scroll, in points, for the scroll bar at the right edge.
    let verticalScrollPosition = PanelScrollPosition()
    /// The chord row over the ruler, scrolled along by the canvas.
    weak var chordLane: ChordLaneCanvas?
    /// The canvas's left edge in timeline ticks (not published, as above).
    var scrollTick: Double = 0
    /// Shows the chord track over the ruler, when the project has one. Kept
    /// for the next launch.
    @Published public var showsChordLane = UserDefaults.standard.object(forKey: PianoRollController.chordLaneKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(showsChordLane, forKey: Self.chordLaneKey) }
    }
    private static let chordLaneKey = "pianoRoll.chordLane"
    /// Colours the notes by the chord track: red when not in the chord.
    @Published public var marksNotesOutsideChords = false
    /// The same, where it applies: a drum's notes have no pitch to compare.
    public var coloursByChord: Bool { marksNotesOutsideChords && project?.chordTrack != nil && drumKit == nil }
    @Published public private(set) var clipID: UUID?
    @Published public var tool: Tool = .arrow
    @Published public var lane: Lane = .velocity
    /// The lanes that always have a tab, chosen in the dialog the three-line
    /// tab opens. Velocity is always one of them. For the whole app, kept for
    /// the next launch.
    @Published public private(set) var shownLanes: Set<Lane> = PianoRollController.savedShownLanes()
    @Published public var isShowingLaneSetup = false
    private static let shownLanesKey = "pianoRoll.lanes"

    private static func savedShownLanes() -> Set<Lane> {
        guard let saved = UserDefaults.standard.stringArray(forKey: shownLanesKey) else { return Lane.defaults }
        return Set(Lane.all.filter { saved.contains($0.id) }).union([.velocity])
    }

    /// The lanes the track in the piano roll has events for, in its clips'
    /// visible parts. Their tabs have a ＊, and are there without being
    /// chosen. See `refreshUsedLanes`.
    public private(set) var usedLanes: Set<Lane> = []

    /// The tabs, left to right: the chosen ones, those the track has events
    /// for, and the one in view (so erasing its last event does not close it).
    public var laneTabs: [Lane] {
        let tabs = shownLanes.union(usedLanes).union([lane])
        // Control changes the dialog does not offer come last, by number.
        let others = tabs.subtracting(Lane.all).sorted { ($0.controlNumber ?? 0) < ($1.controlNumber ?? 0) }
        return Lane.all.filter(tabs.contains) + others
    }

    /// Looks the track's clips through for `usedLanes`: when a clip opens and
    /// when the content changes, not at each drawing.
    func refreshUsedLanes() {
        var lanes: Set<Lane> = []
        for clip in track?.midiClips ?? [] {
            let visible = clip.contentOffsetTicks..<(clip.contentOffsetTicks + clip.lengthTicks)
            for event in clip.events where visible.contains(event.tick) {
                switch event.kind {
                case 0xE0: lanes.insert(.pitchBend)
                case 0xD0: lanes.insert(.aftertouch)
                // 120 and up are channel mode messages, not controls.
                case 0xB0 where event.data1 < 120: lanes.insert(.control(event.data1))
                default: break
                }
            }
        }
        usedLanes = lanes
    }

    /// Changes which lanes have a tab. The events themselves stay as they
    /// are; hiding the lane in view shows the velocity, unless the track has
    /// events for it.
    public func setShownLanes(_ lanes: Set<Lane>) {
        shownLanes = lanes.union([.velocity])
        closeLaneWithoutTab()
        UserDefaults.standard.set(Lane.all.filter(shownLanes.contains).map(\.id), forKey: Self.shownLanesKey)
    }

    private func closeLaneWithoutTab() {
        if !shownLanes.contains(lane), !usedLanes.contains(lane) { lane = .velocity }
    }
    /// Note value of the grid: 4 = quarter, 16 = sixteenth.
    @Published public var gridDivision: Int = 16
    @Published public var isTripletGrid = false
    /// Velocity of the notes drawn with the pencil.
    @Published public var defaultVelocity: Int = 100
    /// Plays a note when it is drawn, picked or moved to another pitch (the
    /// toolbar's speaker button). The keyboard sounds either way.
    @Published public var auditionsNotes = true
    /// Selected notes, as indices into the clip's notes.
    @Published public var selection: Set<Int> = [] {
        didSet { if !selection.isEmpty, lanePointSelection != nil { lanePointSelection = nil } }
    }
    /// The points selected in the lower lane, with what they were selected
    /// from: once the events change in another way (undo, a recording), the
    /// indices mean nothing. Notes and points are never selected together,
    /// so Delete and ← → act on what is seen selected.
    @Published private var lanePointSelection: (clipID: UUID, lane: Lane, events: [MIDIChannelEvent], indices: Set<Int>)?
    /// True while the piano roll has the keyboard (edit keys go to it).
    public var hasKeyFocus = false
    /// Horizontal zoom (points per tick) and the height of a key row.
    @Published public var pixelsPerTick: Double = 0.0625
    @Published public var rowHeight: Double = 12
    public static let zoomRange = 0.005...1.0
    public static let rowHeightRange = 6.0...30.0
    /// Height of the lane under the notes, dragged by the empty part of its
    /// tab row. Kept for the next launch.
    @Published public var laneHeight: Double = PianoRollController.savedLaneHeight() {
        didSet { UserDefaults.standard.set(laneHeight, forKey: Self.laneHeightKey) }
    }
    public static let defaultLaneHeight = 80.0
    /// Half to twice the default.
    public static let laneHeightRange = 40.0...160.0
    private static let laneHeightKey = "pianoRoll.laneHeight"

    private static func savedLaneHeight() -> Double {
        guard let saved = UserDefaults.standard.object(forKey: laneHeightKey) as? Double else { return defaultLaneHeight }
        return min(laneHeightRange.upperBound, max(laneHeightRange.lowerBound, saved))
    }
    /// Drums shown as one row, when the rows are grouped by drum.
    @Published public var foldedDrums: Set<String> = []
    /// What [Q] moves to the grid. Start and end toggle separately;
    /// "keep length" moves the start and the end with it, and excludes the
    /// other two (see the setters below).
    @Published public private(set) var quantizesStart = true
    @Published public private(set) var quantizesEnd = false
    @Published public private(set) var quantizeKeepsLength = false
    /// How far the quantize moves notes toward the grid, in percent.
    @Published public var quantizeStrength: Int = 100
    /// How late the quantize puts every second grid line, in percent of a
    /// step: 0 is straight, 33 a triplet feel, 50 dotted. Not for a triplet grid.
    @Published public var quantizeSwing: Int = 0
    public static let quantizeSwingRange = 0...50

    public func toggleQuantizeStart() {
        quantizesStart.toggle()
        if quantizesStart { quantizeKeepsLength = false }
    }

    public func toggleQuantizeEnd() {
        quantizesEnd.toggle()
        if quantizesEnd { quantizeKeepsLength = false }
    }

    public func toggleQuantizeKeepsLength() {
        quantizeKeepsLength.toggle()
        if quantizeKeepsLength {
            quantizesStart = false
            quantizesEnd = false
        }
    }

    public var canQuantize: Bool {
        hasSelection && (quantizesStart || quantizesEnd || quantizeKeepsLength)
    }

    /// The quantize and the adjustments change the selected notes only (and
    /// nothing without a selection).
    public var hasSelection: Bool {
        clip != nil && !selection.isEmpty
    }

    /// Moves the selected notes to the nearest grid lines, or by the
    /// strength's share of the way there, as the quantize mode says. A note
    /// whose end would reach its start keeps one grid step.
    public func quantize() {
        guard let clip, canQuantize else { return }
        let targets = Array(selection)
        let step = gridTicks
        let strength = Double(max(1, min(100, quantizeStrength))) / 100
        let swing = isTripletGrid ? 0 : quantizeSwing
        let map = project?.tempoMap ?? TempoMap()
        let nearest = { (tick: Int) -> Int in
            let line = map.gridLine(nearestToTick: tick, step: step, swing: swing)
            return tick + Int((Double(line - tick) * strength).rounded())
        }
        beginEdit()
        var notes = clip.notes
        for index in targets where notes.indices.contains(index) {
            let start = clip.timelineTick(ofContentTick: notes[index].startTick)
            let end = start + notes[index].lengthTicks
            var newStart = start
            var newEnd = end
            if quantizeKeepsLength {
                newStart = nearest(start)
                newEnd = newStart + notes[index].lengthTicks
            } else {
                if quantizesStart { newStart = nearest(start) }
                if quantizesEnd { newEnd = nearest(end) }
                if newEnd <= newStart { newEnd = newStart + step }
            }
            notes[index].startTick += newStart - start
            notes[index].lengthTicks = newEnd - newStart
        }
        clip.notes = notes
        endEdit()
    }

    /// Shows the same time span as the arranger (scrolling with it while it
    /// follows the playhead). Turned off when the piano roll is scrolled or
    /// zoomed by hand.
    @Published public var followsArranger = false
    /// Raised to make the canvas fit the clip in view (it was opened).
    @Published public private(set) var scrollRequest = 0

    weak var project: ProjectState?
    /// What was copied last: notes, or points of the lower lane (their ticks
    /// from the first one). Never both.
    private var clipboard: [MIDINote] = []
    private var pointClipboard: (lane: Lane, events: [MIDIChannelEvent])?
    /// The clip as an edit began, to tell whether it changed.
    private var editStartState: (notes: [MIDINote], events: [MIDIChannelEvent], start: Int, length: Int, offset: Int)?
    private var heldAuditions: Set<UInt8> = []

    public static let divisions = [1, 2, 4, 8, 16, 32]

    // MARK: Target

    public var track: AudioTrack? {
        project?.tracks.first { $0.id == trackID }
    }

    public var clip: MIDIClip? {
        track?.midiClips.first { $0.id == clipID }
    }

    /// The other clips on the track, shown grey around the open one.
    var otherClips: [MIDIClip] {
        track?.midiClips.filter { $0.id != clipID } ?? []
    }

    /// Pitches the drum rows must have: the clip's, and its neighbours'.
    var shownPitches: Set<Int> {
        var pitches = Set((clip?.notes ?? []).map { Int($0.pitch) })
        for other in otherClips { pitches.formUnion(other.audibleNotes.map { Int($0.pitch) }) }
        return pitches
    }

    func open(trackID: UUID, clipID: UUID) {
        if self.clipID != clipID {
            selection = []
        }
        let isOtherTrack = self.trackID != trackID
        self.trackID = trackID
        self.clipID = clipID
        refreshUsedLanes()
        if isOtherTrack { closeLaneWithoutTab() }
        scrollRequest += 1
    }

    /// A zoom by hand (buttons, wheel), which ends following the arranger.
    public func zoom(by factor: Double) {
        followsArranger = false
        pixelsPerTick = min(Self.zoomRange.upperBound, max(Self.zoomRange.lowerBound, pixelsPerTick * factor))
    }

    public func zoomRows(by factor: Double) {
        rowHeight = min(Self.rowHeightRange.upperBound, max(Self.rowHeightRange.lowerBound, rowHeight * factor))
    }

    /// The selected indices that still have a note, in order. A recording in
    /// replace mode can remove notes while they are selected.
    func validSelection(in clip: MIDIClip) -> [Int] {
        selection.filter { clip.notes.indices.contains($0) }.sorted()
    }

    /// Drops indices an undo or another edit left without a note.
    func validateSelection() {
        let count = clip?.notes.count ?? 0
        let valid = selection.filter { $0 < count }
        if valid != selection {
            selection = valid
        }
    }

    // MARK: Grid

    /// Ticks of one grid step.
    public var gridTicks: Int {
        let straight = MIDITiming.ticksPerBeat * 4 / max(1, gridDivision)
        return isTripletGrid ? straight * 2 / 3 : straight
    }

    /// `tick` on the grid while snapping is on.
    public func snapped(_ tick: Int) -> Int {
        guard project?.snapToGrid ?? true else { return max(0, tick) }
        SnapIndicator.shared.noteSnap()
        return (project?.tempoMap ?? TempoMap()).gridLine(nearestToTick: tick, step: gridTicks)
    }

    /// The grid step at or before `tick` while snapping is on.
    public func snappedDown(_ tick: Int) -> Int {
        guard project?.snapToGrid ?? true else { return max(0, tick) }
        SnapIndicator.shared.noteSnap()
        return (project?.tempoMap ?? TempoMap()).gridLine(atOrBeforeTick: tick, step: gridTicks)
    }

    // MARK: Points of the lower lane

    /// Selected points of the lane in view, as indices into the clip's events.
    public var selectedLanePoints: Set<Int> {
        get {
            guard let clip, let held = lanePointSelection, held.clipID == clip.id, held.lane == lane,
                  held.events == clip.events else { return [] }
            return held.indices
        }
        set {
            guard let clip, !newValue.isEmpty else {
                if lanePointSelection != nil { lanePointSelection = nil }
                return
            }
            if !selection.isEmpty { selection = [] }
            lanePointSelection = (clip.id, lane, clip.events, newValue)
        }
    }

    /// Moves the points `targets` of `events` by `ticks` in time, all by the
    /// same amount and inside the clip's visible part, and selects them.
    /// `events` is the state at the press, so a drag back restores all.
    ///
    /// Points selected side by side move as one piece of the graph: other
    /// points of the lane where the piece lands are replaced. Those it only
    /// jumps over stay.
    func moveLanePoints(_ targets: Set<Int>, of events: [MIDIChannelEvent], byTicks ticks: Int) {
        guard let clip, let first = targets.map({ events[$0].tick }).min(),
              let last = targets.map({ events[$0].tick }).max() else { return }
        let start = clip.contentOffsetTicks
        let shift = max(start - first, min(start + clip.lengthTicks - 1 - last, ticks))
        var replaced: Set<Int> = []
        if shift != 0 {
            let visible = start..<(start + clip.lengthTicks)
            let points = events.indices.filter { lane.shows(events[$0]) && visible.contains(events[$0].tick) }
            for channelPoints in Dictionary(grouping: points, by: { events[$0].channel }).values {
                let order = channelPoints.sorted { (events[$0].tick, $0) < (events[$1].tick, $1) }
                let others = order.filter { !targets.contains($0) }
                for piece in order.split(whereSeparator: { !targets.contains($0) }) {
                    guard let from = piece.first, let to = piece.last else { continue }
                    let span = (events[from].tick + shift)...(events[to].tick + shift)
                    replaced.formUnion(others.filter { span.contains(events[$0].tick) })
                }
            }
        }
        // In time order again; events at the same tick keep their order.
        let moved = events.enumerated().filter { !replaced.contains($0.offset) }.map { item -> (index: Int, event: MIDIChannelEvent) in
            var event = item.element
            if targets.contains(item.offset) { event.tick += shift }
            return (item.offset, event)
        }.sorted { ($0.event.tick, $0.index) < ($1.event.tick, $1.index) }
        clip.events = moved.map(\.event)
        selectedLanePoints = Set(moved.indices.filter { targets.contains(moved[$0].index) })
    }

    /// Changes the values of the points `targets` of `events` by the same
    /// amount, each within the lane's range, and selects them.
    func changeLanePoints(_ targets: Set<Int>, of events: [MIDIChannelEvent], byValue change: Int) {
        guard let clip else { return }
        var result = events
        for index in targets {
            let event = events[index]
            if let changed = lane.event(tick: event.tick, value: lane.value(of: event) + change, channel: event.channel) {
                result[index] = changed
            }
        }
        clip.events = result
        selectedLanePoints = targets
    }

    private func deleteSelectedLanePoints() {
        let targets = selectedLanePoints
        guard let clip, !targets.isEmpty else { return }
        beginEdit()
        clip.events = clip.events.enumerated().filter { !targets.contains($0.offset) }.map(\.element)
        selectedLanePoints = []
        endEdit()
    }

    // MARK: Edits

    /// Starts an undoable edit (a gesture or a command).
    public func beginEdit() {
        project?.beginClipEdit()
        if let clip, editStartState == nil {
            editStartState = (clip.notes, clip.events, clip.startTick, clip.lengthTicks, clip.contentOffsetTicks)
        }
    }

    /// Ends the edit: the clip grows to hold its notes, and playback follows
    /// (not after a click that changed nothing, which would cut the notes
    /// sounding while playing).
    public func endEdit() {
        let before = editStartState
        editStartState = nil
        if let clip {
            // Only notes this edit added or changed widen the clip: notes a
            // trim hides stay hidden.
            var unchanged = Dictionary(grouping: before?.notes ?? [], by: { $0 }).mapValues(\.count)
            let edited = clip.notes.filter { note in
                if let count = unchanged[note], count > 0 {
                    unchanged[note] = count - 1
                    return false
                }
                return true
            }
            fit(clip, toHold: edited)
        }
        project?.endClipEdit()
        if let project, let clip, let before,
           before.notes != clip.notes || before.events != clip.events || before.start != clip.startTick
            || before.length != clip.lengthTicks || before.offset != clip.contentOffsetTicks {
            project.audioEngine.syncAfterClipEdit(project.tracks, fxChannels: project.fxChannels)
        }
        validateSelection()
    }

    /// Widens the clip (to the bar) so `notes` lie inside it, keeping the
    /// notes where they are.
    private func fit(_ clip: MIDIClip, toHold notes: [MIDINote]) {
        guard !notes.isEmpty else { return }
        let map = project?.tempoMap ?? TempoMap()
        let first = notes.map { clip.timelineTick(ofContentTick: $0.startTick) }.min() ?? clip.startTick
        let last = notes.map { clip.timelineTick(ofContentTick: $0.endTick) }.max() ?? clip.endTick
        if first < clip.startTick {
            let start = map.barStart(atTick: first)
            let delta = clip.startTick - start
            clip.startTick = start
            clip.contentOffsetTicks -= delta
            clip.lengthTicks += delta
        }
        if last > clip.endTick {
            clip.lengthTicks = map.barEnd(atTick: last) - clip.startTick
        }
    }

    /// Adds a note at timeline `tick`; returns its index.
    @discardableResult
    public func addNote(atTimelineTick tick: Int, pitch: Int, lengthTicks: Int, velocity: Int? = nil) -> Int? {
        guard let clip else { return nil }
        let note = MIDINote(
            startTick: tick - clip.startTick + clip.contentOffsetTicks,
            lengthTicks: lengthTicks,
            pitch: UInt8(clamping: pitch),
            velocity: UInt8(clamping: velocity ?? defaultVelocity)
        )
        clip.notes.append(note)
        return clip.notes.count - 1
    }

    /// Removes notes, keeping the selection on the notes that remain.
    public func deleteNotes(_ indices: Set<Int>) {
        guard let clip, !indices.isEmpty else { return }
        let remaining = clip.notes.indices.filter { !indices.contains($0) }
        let newIndex = Dictionary(uniqueKeysWithValues: remaining.enumerated().map { ($1, $0) })
        clip.notes = remaining.map { clip.notes[$0] }
        selection = Set(selection.compactMap { newIndex[$0] })
    }

    /// Timeline tick where note `index` starts.
    public func timelineStart(of index: Int) -> Int? {
        guard let clip, clip.notes.indices.contains(index) else { return nil }
        return clip.timelineTick(ofContentTick: clip.notes[index].startTick)
    }

    /// Deletes the selected notes, or the points selected in the lower lane.
    public func deleteSelection() {
        guard !selection.isEmpty else {
            deleteSelectedLanePoints()
            return
        }
        beginEdit()
        deleteNotes(selection)
        selection = []
        endEdit()
    }

    /// Moves the selected notes `semitones` up (down when negative); none
    /// goes past the keyboard's ends.
    public func transposeSelection(by semitones: Int) {
        guard let clip else { return }
        let targets = validSelection(in: clip)
        guard !targets.isEmpty else { return }
        let pitches = targets.map { Int(clip.notes[$0].pitch) }
        let low = pitches.min() ?? 0
        let high = pitches.max() ?? 127
        let shift = max(-low, min(127 - high, semitones))
        guard shift != 0 else { return }
        beginEdit()
        var notes = clip.notes
        for index in targets {
            notes[index].pitch = UInt8(Int(notes[index].pitch) + shift)
        }
        clip.notes = notes
        endEdit()
        if let top = targets.max(by: { notes[$0].pitch < notes[$1].pitch }) {
            audition(pitch: Int(notes[top].pitch), velocity: Int(notes[top].velocity))
        }
    }

    /// The finest move of the ← → keys (with Option), in ticks.
    static let fineMoveTicks = 10

    /// Moves the selected notes `ticks` later (earlier when negative); the
    /// first stops at the timeline's start. With points selected in the lower
    /// lane, moves those.
    public func moveSelection(byTicks ticks: Int) {
        guard let clip else { return }
        let points = selectedLanePoints
        if !points.isEmpty {
            beginEdit()
            moveLanePoints(points, of: clip.events, byTicks: ticks)
            endEdit()
            return
        }
        let targets = validSelection(in: clip)
        guard let first = targets.map({ clip.timelineTick(ofContentTick: clip.notes[$0].startTick) }).min() else { return }
        let shift = max(-first, ticks)
        guard shift != 0 else { return }
        beginEdit()
        var notes = clip.notes
        for index in targets { notes[index].startTick += shift }
        clip.notes = notes
        endEdit()
    }

    /// ⌘D: copies of the selected notes right after them, which become the
    /// selection, so repeating it goes on. The block copied runs over whole
    /// bars when it is longer than a bar, whole beats when longer than a
    /// beat, else whole grid steps: a pattern whose last note ends early
    /// still repeats in time.
    public func duplicateSelection() {
        guard let clip, let project, !project.audioEngine.isRecording else { return }
        let sources = validSelection(in: clip).map { clip.notes[$0] }
        guard let first = sources.map({ clip.timelineTick(ofContentTick: $0.startTick) }).min(),
              let last = sources.map({ clip.timelineTick(ofContentTick: $0.endTick) }).max() else { return }
        let meter = project.tempoMap.meter(atTick: first)
        // A played note may start or end a little past its line.
        let slack = 60
        let span = last - first - slack
        let unit = span > meter.ticksPerBar ? meter.ticksPerBar : (span > meter.ticksPerBeat ? meter.ticksPerBeat : gridTicks)
        let play = min(slack, unit / 4)
        // Counted from where the time signature begins.
        let origin = project.tempoMap.bar(project.tempoMap.meterChange(atTick: first + play).bar).startTick
        let blockStart = (first + play - origin) / unit * unit
        let blockEnd = (last - play - origin + unit - 1) / unit * unit
        let offset = max(unit, blockEnd - blockStart)
        beginEdit()
        let firstCopy = clip.notes.count
        clip.notes += sources.map { note in
            var copy = note
            copy.startTick += offset
            return copy
        }
        selection = Set(firstCopy..<clip.notes.count)
        endEdit()
    }

    // MARK: Drum rows

    /// The kit's keys when there is a drum map for the track's instrument:
    /// the rows are then grouped by drum.
    var drumKit: [DrumMap.Drum]? {
        guard let instrument = track?.instrument else { return nil }
        return DrumMap.map(subtype: instrument.componentSubType,
                           manufacturer: instrument.componentManufacturer)?.drums
    }

    func makeDrumLayout() -> DrumRollLayout? {
        guard let drumKit else { return nil }
        let pitches = shownPitches
        return DrumRollLayout(drums: drumKit, folded: foldedDrums,
                              otherPitches: DrumRollLayout.otherPitches(of: pitches, drums: drumKit),
                              otherName: String(localized: "Other"),
                              noteName: PianoRollCanvas.noteName)
    }

    public func toggleDrumFolded(_ id: String) {
        if foldedDrums.remove(id) == nil {
            foldedDrums.insert(id)
        }
    }

    /// Moves each selected note to the next way of striking its drum
    /// (`step` -1: the row above). At the drum's end it stays, or with
    /// `crossesDrums` goes on to the next drum. Returns the pitch of the first
    /// note moved.
    @discardableResult
    func moveSelectionToVariation(step: Int, crossesDrums: Bool = false) -> Int? {
        guard let clip, !selection.isEmpty, let layout = makeDrumLayout() else { return nil }
        var notes = clip.notes
        var first: (pitch: Int, velocity: Int)?
        for index in selection.sorted() where notes.indices.contains(index) {
            guard let pitch = layout.variation(from: Int(notes[index].pitch), step: step, crossesDrums: crossesDrums) else { continue }
            notes[index].pitch = UInt8(pitch)
            if first == nil { first = (pitch, Int(notes[index].velocity)) }
        }
        guard let first else { return nil }
        beginEdit()
        clip.notes = notes
        endEdit()
        audition(pitch: first.pitch, velocity: first.velocity)
        return first.pitch
    }

    // MARK: Adjustments (inspector)

    /// Settings of the inspector's Adjust section.
    @Published public var fixedLengthDivision: Int = 16
    @Published public var fixedLengthIsTriplet = false
    @Published public var fixedVelocity: Int = 100
    @Published public var velocityScalePercent: Int = 100
    @Published public var velocityOffset: Int = 0
    @Published public var transposeSemitones: Int = 0

    /// Changes the selected notes in one undo step.
    private func adjustSelection(_ change: (inout [MIDINote], [Int]) -> Void) {
        guard let clip, !selection.isEmpty else { return }
        beginEdit()
        var notes = clip.notes
        change(&notes, selection.filter { notes.indices.contains($0) }.sorted())
        clip.notes = notes
        endEdit()
    }

    /// Every selected note gets the fixed length (its start stays).
    public func applyFixedLength() {
        let straight = MIDITiming.ticksPerBeat * 4 / max(1, fixedLengthDivision)
        let length = fixedLengthIsTriplet ? straight * 2 / 3 : straight
        adjustSelection { notes, targets in
            for index in targets { notes[index].lengthTicks = length }
        }
    }

    /// Notes starting closer together than this (a 32nd note) are a chord
    /// for the legato, even when not played at quite the same time.
    private static let chordSpreadTicks = MIDITiming.ticksPerBeat / 8

    /// Each selected note ends where the next selected one starts, longer or
    /// shorter; the last ones keep their length. When the selection is one
    /// note or chord, the clip's next note counts instead.
    public func applyLegato() {
        guard let clip else { return }
        let targets = validSelection(in: clip)
        let selectedStarts = targets.map { clip.notes[$0].startTick }.sorted()
        guard let first = selectedStarts.first, let last = selectedStarts.last else { return }
        let starts = last - first >= Self.chordSpreadTicks
            ? selectedStarts
            : clip.audibleNotes.filter { !$0.isMuted }.map(\.startTick).sorted()
        adjustSelection { notes, targets in
            for index in targets {
                let start = notes[index].startTick
                if let next = starts.first(where: { $0 - start >= Self.chordSpreadTicks }) {
                    notes[index].lengthTicks = next - start
                }
            }
        }
    }

    /// Among the selected notes, a note overlapping the next one of the
    /// same pitch ends where that one starts (see `MIDINote.overlapFixes`).
    public func removeOverlaps() {
        guard let clip, !selection.isEmpty else { return }
        beginEdit()
        removeOverlaps(in: clip)
        endEdit()
    }

    /// The overlap removal itself (inside an edit already begun).
    private func removeOverlaps(in clip: MIDIClip) {
        let targets = selection.filter { clip.notes.indices.contains($0) }.sorted()
        let fixes = MIDINote.overlapFixes(targets.map { clip.notes[$0] })
        guard !fixes.lengths.isEmpty || !fixes.removed.isEmpty else { return }
        var notes = clip.notes
        for (position, length) in fixes.lengths {
            notes[targets[position]].lengthTicks = length
        }
        clip.notes = notes
        deleteNotes(Set(fixes.removed.map { targets[$0] }))
    }

    // MARK: Swing

    /// Swing ranges: velocity in velocity steps, start in 1/128 of a 4/4 bar.
    @Published public var swingVelocityDown: Int = 10
    @Published public var swingVelocityUp: Int = 10
    @Published public var swingStartEarlier: Int = 10
    @Published public var swingStartLater: Int = 10
    /// Ticks in one swing step: a note length, the same in every meter.
    public static var swingStepTicks: Int { MusicalMeter.common.ticksPerBar / 128 }

    /// Moves each selected note's start and changes its velocity by random
    /// amounts within the swing ranges (its length stays), then removes the
    /// overlaps this made; one undo step. A note stays inside the clip as it
    /// is: a shift that would take its start or end past an edge stops at
    /// the edge (a note already past one is not moved further out).
    public func applySwing() {
        guard let clip, !selection.isEmpty else { return }
        beginEdit()
        var notes = clip.notes
        let step = Self.swingStepTicks
        let clipStart = clip.contentOffsetTicks
        let clipEnd = clip.contentOffsetTicks + clip.lengthTicks
        for index in selection where notes.indices.contains(index) {
            let note = notes[index]
            let random = Int.random(in: -(swingStartEarlier * step)...(swingStartLater * step))
            let earliestShift = min(0, clipStart - note.startTick)
            let latestShift = max(0, clipEnd - note.endTick)
            let shift = max(earliestShift, min(latestShift, random))
            notes[index].startTick = note.startTick + shift
            let velocity = Int(notes[index].velocity) + Int.random(in: -swingVelocityDown...swingVelocityUp)
            notes[index].velocity = UInt8(max(1, min(127, velocity)))
        }
        clip.notes = notes
        removeOverlaps(in: clip)
        endEdit()
    }

    private static func clampedVelocity(_ value: Double) -> UInt8 {
        UInt8(max(1, min(127, Int(value.rounded()))))
    }

    public func applyFixedVelocity() {
        adjustSelection { notes, targets in
            for index in targets { notes[index].velocity = Self.clampedVelocity(Double(fixedVelocity)) }
        }
    }

    public func applyVelocityScale() {
        adjustSelection { notes, targets in
            for index in targets {
                notes[index].velocity = Self.clampedVelocity(Double(notes[index].velocity) * Double(velocityScalePercent) / 100)
            }
        }
    }

    public func applyVelocityOffset() {
        adjustSelection { notes, targets in
            for index in targets {
                notes[index].velocity = Self.clampedVelocity(Double(Int(notes[index].velocity) + velocityOffset))
            }
        }
    }

    /// Mutes (or unmutes) the selected notes.
    public func setSelectionMuted(_ muted: Bool) {
        guard let clip, !selection.isEmpty else { return }
        beginEdit()
        var notes = clip.notes
        for index in selection where notes.indices.contains(index) {
            notes[index].isMuted = muted
        }
        clip.notes = notes
        endEdit()
    }

    public var selectionHasMutedNotes: Bool {
        guard let clip else { return false }
        return selection.contains { clip.notes.indices.contains($0) && clip.notes[$0].isMuted }
    }

    public var selectionHasUnmutedNotes: Bool {
        guard let clip else { return false }
        return selection.contains { clip.notes.indices.contains($0) && !clip.notes[$0].isMuted }
    }

    public var canPaste: Bool { !clipboard.isEmpty || pointClipboard != nil }

    /// Selects the notes inside the clip (those a trim hides are left out).
    public func selectAll() {
        guard let clip else { return }
        let visible = clip.contentOffsetTicks..<(clip.contentOffsetTicks + clip.lengthTicks)
        selection = Set(clip.notes.indices.filter { visible.contains(clip.notes[$0].startTick) })
    }

    // MARK: Clipboard

    /// Copies the selected notes, or the points selected in the lower lane.
    public func copySelection() {
        guard let clip else { return }
        let points = selectedLanePoints
        if !points.isEmpty {
            let events = points.sorted().map { clip.events[$0] }.sorted { $0.tick < $1.tick }
            let first = events[0].tick
            clipboard = []
            pointClipboard = (lane, events.map { event in
                var copy = event
                copy.tick -= first
                return copy
            })
            return
        }
        let notes = validSelection(in: clip).map { clip.notes[$0] }
        guard !notes.isEmpty else { return }
        let origin = notes.map { clip.timelineTick(ofContentTick: $0.startTick) }.min() ?? 0
        pointClipboard = nil
        clipboard = notes.map { note in
            var copy = note
            copy.startTick = clip.timelineTick(ofContentTick: note.startTick) - origin
            return copy
        }
    }

    public func cutSelection() {
        guard !selection.isEmpty || !selectedLanePoints.isEmpty else { return }
        copySelection()
        deleteSelection()
    }

    /// Pastes at the playhead (on the grid); the pasted notes are selected.
    public func paste() {
        if pointClipboard != nil {
            pastePoints()
            return
        }
        guard let clip, let project, !clipboard.isEmpty else { return }
        let origin = snappedDown(project.tempoMap.tick(atSeconds: project.audioEngine.currentTime))
        beginEdit()
        var added: Set<Int> = []
        for note in clipboard {
            var copy = note
            copy.startTick = origin + note.startTick - clip.startTick + clip.contentOffsetTicks
            clip.notes.append(copy)
            added.insert(clip.notes.count - 1)
        }
        selection = added
        endEdit()
    }

    /// Pastes the copied points into the lane in view (into their own one from
    /// the velocity), the first at the playhead (on the grid). The lane's
    /// points they cover are replaced; what falls outside the clip is left out.
    private func pastePoints() {
        guard let clip, let project, let copied = pointClipboard, let length = copied.events.last?.tick else { return }
        let origin = snappedDown(project.tempoMap.tick(atSeconds: project.audioEngine.currentTime))
            - clip.startTick + clip.contentOffsetTicks
        let visible = clip.contentOffsetTicks..<(clip.contentOffsetTicks + clip.lengthTicks)
        let target = lane == .velocity ? copied.lane : lane
        let pasted = copied.events.compactMap { event in
            target.event(tick: origin + event.tick, value: target.value(copied.lane.value(of: event), from: copied.lane),
                         channel: event.channel)
        }.filter { visible.contains($0.tick) }
        guard !pasted.isEmpty else {
            NSSound.beep()
            return
        }
        beginEdit()
        lane = target
        let span = max(origin, visible.lowerBound)...min(origin + length, visible.upperBound - 1)
        let channels = Set(pasted.map(\.channel))
        let kept = clip.events.filter { !(target.shows($0) && span.contains($0.tick) && channels.contains($0.channel)) }
        // In time order; at the same tick the pasted ones come last.
        let merged = (kept.map { ($0, false) } + pasted.map { ($0, true) }).enumerated()
            .sorted { ($0.element.0.tick, $0.offset) < ($1.element.0.tick, $1.offset) }.map(\.element)
        clip.events = merged.map(\.0)
        selectedLanePoints = Set(merged.indices.filter { merged[$0].1 })
        endEdit()
    }

    /// Edit keys while the piano roll has the keyboard; false leaves the
    /// command to the arranger.
    public func handle(cut: Bool = false, copy: Bool = false, paste: Bool = false,
                       selectAll: Bool = false, clear: Bool = false, toggleMute: Bool = false,
                       delete: Bool = false) -> Bool {
        guard hasKeyboard else { return false }
        if cut { cutSelection() }
        if copy { copySelection() }
        if paste { self.paste() }
        if selectAll { self.selectAll() }
        if clear {
            selection = []
            selectedLanePoints = []
        }
        // ⌘M: mutes the selected notes, or unmutes them when all are muted.
        if toggleMute { setSelectionMuted(selectionHasUnmutedNotes) }
        if delete { deleteSelection() }
        return true
    }

    /// True while the piano roll has the keyboard (clicked, with a clip open).
    public var hasKeyboard: Bool {
        hasKeyFocus && clip != nil
    }

    // MARK: Audition

    /// Plays `pitch` briefly on the track's instrument.
    public func audition(pitch: Int, velocity: Int) {
        guard auditionsNotes else { return }
        startAudition(pitch: pitch, velocity: velocity)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.stopAudition(pitch: pitch)
        }
    }

    /// Holds `pitch` until `stopAudition` (the keyboard, which always sounds).
    public func startAudition(pitch: Int, velocity: Int) {
        guard let trackID, let engine = project?.audioEngine else { return }
        let key = UInt8(clamping: pitch)
        if heldAuditions.contains(key) {
            engine.sendLiveMIDI(to: trackID, status: 0x80, data1: key, data2: 0)
        }
        heldAuditions.insert(key)
        engine.sendLiveMIDI(to: trackID, status: 0x90, data1: key, data2: UInt8(clamping: max(1, velocity)))
    }

    public func stopAudition(pitch: Int) {
        let key = UInt8(clamping: pitch)
        guard heldAuditions.remove(key) != nil, let trackID, let engine = project?.audioEngine else { return }
        engine.sendLiveMIDI(to: trackID, status: 0x80, data1: key, data2: 0)
    }
}

/// The controller lanes: which events each shows and how their values map.
extension PianoRollController.Lane {
    public var title: String {
        switch self {
        case .velocity: return String(localized: "Velocity")
        case .pitchBend: return String(localized: "Pitch Bend")
        case .aftertouch: return String(localized: "Aftertouch")
        case .control(let number): return Self.controlName(number)
        }
    }

    private static func controlName(_ number: UInt8) -> String {
        switch number {
        case 1: return String(localized: "Modulation")
        case 2: return String(localized: "Breath Controller")
        case 4: return String(localized: "Foot Controller")
        case 5: return String(localized: "Portamento Time")
        case 6: return String(localized: "Data Entry MSB")
        case 7: return String(localized: "Main Volume")
        case 8: return String(localized: "Balance Controller")
        case 10: return String(localized: "Pan")
        case 11: return String(localized: "Expression")
        case 12: return String(localized: "Effect Controller 1")
        case 13: return String(localized: "Effect Controller 2")
        case 33: return String(localized: "Modulation Wheel LSB")
        case 34: return String(localized: "Breath Controller LSB")
        case 36: return String(localized: "Foot Controller LSB")
        case 37: return String(localized: "Portamento Time LSB")
        case 38: return String(localized: "Data Entry LSB")
        case 39: return String(localized: "Main Volume LSB")
        case 40: return String(localized: "Balance Controller LSB")
        case 42: return String(localized: "Pan LSB")
        case 43: return String(localized: "Expression LSB")
        case 44: return String(localized: "Effect Controller 1 LSB")
        case 45: return String(localized: "Effect Controller 2 LSB")
        case 64: return String(localized: "Sustain")
        case 65: return String(localized: "Portamento")
        case 66: return String(localized: "Sostenuto")
        case 67: return String(localized: "Soft Pedal")
        case 68: return String(localized: "Legato Footswitch")
        case 69: return String(localized: "Hold 2")
        case 84: return String(localized: "Portamento Control")
        default: return String(format: "CC %03d", Int(number))
        }
    }

    public var controlNumber: UInt8? {
        guard case .control(let number) = self else { return nil }
        return number
    }

    /// "CC 064" for a control change, nil for the others.
    public var controlNumberText: String? {
        controlNumber.map { String(format: "CC %03d", Int($0)) }
    }

    /// Pedals and switches: off below 64, on from 64.
    public var isSwitch: Bool {
        guard case .control(let number) = self else { return false }
        return (64...69).contains(number)
    }

    /// Highest value: 14 bits for pitch bend, 7 for the others.
    public var maximum: Int { self == .pitchBend ? 16383 : 127 }

    /// Where the graph starts before the first event (bend centred).
    public var restingValue: Int { self == .pitchBend ? 8192 : 0 }

    /// True for the events this lane shows: pitch bend, channel pressure or
    /// one control change. Never for velocity, which is the notes'.
    public func shows(_ event: MIDIChannelEvent) -> Bool {
        switch self {
        case .velocity: return false
        case .pitchBend: return event.kind == 0xE0
        case .control(let number): return event.kind == 0xB0 && event.data1 == number
        case .aftertouch: return event.kind == 0xD0
        }
    }

    public func value(of event: MIDIChannelEvent) -> Int {
        switch self {
        case .velocity: return 0
        case .pitchBend: return Int(event.data2) << 7 | Int(event.data1)
        case .control: return Int(event.data2)
        case .aftertouch: return Int(event.data1)
        }
    }

    /// A value of the lane `other` as this lane's: pitch bend has 14 bits,
    /// its centre against 64.
    func value(_ value: Int, from other: Self) -> Int {
        guard maximum != other.maximum else { return value }
        if maximum < other.maximum { return value >> 7 }
        return value <= 64 ? value << 7 : 8192 + (value - 64) * 8191 / 63
    }

    public func event(tick: Int, value: Int, channel: UInt8) -> MIDIChannelEvent? {
        let value = max(0, min(maximum, value))
        let channel = channel & 0x0F
        switch self {
        case .velocity:
            return nil
        case .pitchBend:
            return MIDIChannelEvent(tick: tick, status: 0xE0 | channel, data1: UInt8(value & 0x7F), data2: UInt8(value >> 7))
        case .control(let number):
            return MIDIChannelEvent(tick: tick, status: 0xB0 | channel, data1: number, data2: UInt8(value))
        case .aftertouch:
            return MIDIChannelEvent(tick: tick, status: 0xD0 | channel, data1: UInt8(value))
        }
    }
}
