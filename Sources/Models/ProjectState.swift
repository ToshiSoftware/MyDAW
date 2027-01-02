import Foundation
import SwiftUI
import Combine
import AppKit
import UniformTypeIdentifiers
import AVFoundation

/// A strip's insert list: a track's, an FX channel's, or the master's.
public enum PluginChain: Equatable {
    case track(UUID)
    case fx(UUID)
    case master
}

/// Clips being dragged. The clips themselves move in time as the pointer
/// moves; they change tracks only when the drag ends, so until then they are
/// hidden in their lanes and drawn as a block that follows the pointer.
public struct ClipDragPreview {
    /// Every clip moving with the drag (the whole selection).
    public let clipIDs: Set<UUID>
    /// Vertical pointer travel since the drag began.
    public var verticalOffset: CGFloat
    /// Tracks down (up when negative) the clips will land; 0 when some clip
    /// would have no track to land on, in which case none changes track.
    public var trackDelta: Int
}

@MainActor
public final class ProjectState: ObservableObject {
    private struct ClipSnapshot: Equatable {
        let id: UUID
        let startTime: Double
        let sourceStartTime: Double
        let duration: Double
        let originalDuration: Double
        let gainDB: Double
        let fadeInDuration: Double
        let fadeOutDuration: Double
        let fadeInCurve: FadeCurve
        let fadeOutCurve: FadeCurve
        let sourceTakeNumber: Int?
        let isMuted: Bool
        let tempo: ClipTempo?
        let fileURL: URL

        var seamSource: ClipSeamSource {
            let available = originalDuration > 0.0
                ? min(duration, max(0.0, originalDuration - sourceStartTime))
                : duration
            return ClipSeamSource(
                span: ClipLayerSpan(
                    id: id,
                    start: startTime,
                    end: startTime + max(0.0, available),
                    fadeIn: fadeInDuration,
                    fadeOut: fadeOutDuration,
                    isMuted: isMuted,
                    fadeInCurve: fadeInCurve,
                    fadeOutCurve: fadeOutCurve
                ),
                fileURL: fileURL,
                origin: startTime - sourceStartTime,
                gainDB: gainDB
            )
        }
    }

    /// A MIDI clip as it was, notes included (MIDI edits are undone the
    /// same way as audio clip edits).
    private struct MIDIClipSnapshot: Equatable {
        let id: UUID
        let startTick: Int
        let lengthTicks: Int
        let contentOffsetTicks: Int
        let isMuted: Bool
        let notes: [MIDINote]
        let events: [MIDIChannelEvent]
    }

    private struct ClipEditSnapshot {
        let clipsByTrack: [UUID: [ClipSnapshot]]
        let selectedClipIDs: [UUID: Set<UUID>]
        let midiClipsByTrack: [UUID: [MIDIClipSnapshot]]
        let selectedMIDIClipIDs: [UUID: Set<UUID>]
        let volumeAutomationByTrack: [UUID: [VolumeAutomationPoint]]
        let masterVolumeAutomation: [VolumeAutomationPoint]
        /// Nil when there was no chord track.
        let chords: [ChordEvent]?
        let tempoMap: TempoMap
        /// Set when the step changed the tempo map: only then does undoing it
        /// bring the old one back (a tempo typed in the transport bar is not
        /// undone by undoing an edit from before it).
        var restoresTempoMap = false
    }

    /// Tracks and folder headers in display order; a folder's tracks follow
    /// its header directly. Changed only through the track and folder
    /// operations, which keep `tracks` and the tracks' folders in step.
    @Published public internal(set) var rows: [ArrangerRow] = [] {
        didSet { rowsDidChange() }
    }
    /// The tracks of `rows`, in the same order (folders left out).
    @Published public internal(set) var tracks: [AudioTrack] = []
    /// Asks the mixer to scroll a track's strip (or a folder's line) to its
    /// left edge.
    public let mixerScrollRequests = PassthroughSubject<UUID, Never>()
    /// What the bottom panel shows: the mixer or the piano roll.
    public enum BottomPanel: String { case mixer, pianoRoll }
    @Published public var bottomPanel: BottomPanel = .mixer
    public let pianoRoll = PianoRollController()
    /// Asks a folded bottom panel to unfold (a clip opened in the piano roll).
    public let bottomPanelOpenRequests = PassthroughSubject<Void, Never>()

    /// Opens a MIDI clip in the piano roll (double-click on the clip).
    public func openPianoRoll(trackId: UUID, clipId: UUID) {
        pianoRoll.open(trackID: trackId, clipID: clipId)
        bottomPanel = .pianoRoll
        bottomPanelOpenRequests.send()
    }
    @Published public var fxChannels: [FXChannel] = []
    @Published public var masterPlugins: [TrackPluginDescriptor] = []
    /// The current track and the mixer channels added to it. Kept in an
    /// object of its own: published here, every view observing the project
    /// (each clip among them) was rebuilt on a click that only changes which
    /// header and strip are highlighted.
    public let trackSelection = TrackSelection()
    public var selectedTrackId: UUID? {
        get { trackSelection.currentTrackID }
        set {
            automationSelection.setMasterTarget(false)
            guard newValue != trackSelection.currentTrackID else { return }
            trackSelection.currentTrackID = newValue
            // The extra mixer targets go with the current track they were
            // added to.
            if !trackSelection.mixerGroupTrackIDs.isEmpty {
                trackSelection.mixerGroupTrackIDs = []
            }
        }
    }
    /// Mixer channels ⇧/⌘-clicked to be operated together with the current
    /// track (which is not in the set).
    public internal(set) var mixerGroupTrackIDs: Set<UUID> {
        get { trackSelection.mixerGroupTrackIDs }
        set {
            if newValue != trackSelection.mixerGroupTrackIDs {
                trackSelection.mixerGroupTrackIDs = newValue
            }
        }
    }
    /// The mixer control being dragged on several channels at once.
    var mixerGroupEdit: MixerGroupEdit?
    /// The drag of a clip handle in progress (see ProjectState+FolderGroup).
    var clipHandleEdit: ClipHandleEdit?
    /// Clips whose start or end is being dragged: their lanes show plain
    /// waveforms meanwhile, as while a clip is moved.
    @Published public var trimmedClipIDs: Set<UUID> = []
    @Published public var clipDragPreview: ClipDragPreview?
    /// Set while the Strip Silence window is open.
    @Published var silencePreview: SilencePreview?
    /// Set while the Change Pitch window is open.
    var clipPitchEditor: ClipPitchEditor?
    /// Its own edits do not close it.
    var isApplyingClipPitch = false
    /// Time range selected across one or more adjacent tracks. Exclusive with
    /// clip selection: making one clears the other.
    @Published public var timeSelection: TimeSelection?
    /// Clips copied or cut with Cmd+C / Cmd+X, ready to paste.
    @Published public internal(set) var clipboard: [ClipboardClip] = []
    @Published public internal(set) var midiClipboard: [MIDIClipboardClip] = []
    /// Start ticks of the MIDI clips being dragged, from when the drag began.
    var midiDragStarts: [UUID: Int] = [:]
    /// The copies an Option-drag left in place, audio and MIDI. They are
    /// taken away again when the drag ends where it began.
    var dragCopyIDs: Set<UUID> = []
    /// The pointer's vertical travel while MIDI clips are dragged to another
    /// track (0 otherwise); the arranger then draws them above the lanes.
    @Published public var midiDragVerticalOffset: CGFloat = 0
    var timeSelectionAnchor: (time: Double, trackIndex: Int)?
    /// Rubber-band rectangle (in the "timelineScroll" space) while dragging
    /// over empty lane space.
    @Published public internal(set) var marqueeRect: CGRect?
    var marqueeBaseSelection: [UUID: Set<UUID>] = [:]
    var groupDragStarts: [UUID: Double] = [:]
    /// Zoom and track-height scale, kept in their own object: they change on
    /// every step of a zoom or height control, and publishing them from here
    /// redrew every view observing the project — the whole mixer among them —
    /// on each step. Only the timeline's views observe it (as an environment
    /// object).
    public let timelineGeometry = TimelineGeometry()
    /// Horizontal zoom factor.
    public var pixelsPerSecond: CGFloat {
        get { timelineGeometry.pixelsPerSecond }
        set {
            guard newValue != timelineGeometry.pixelsPerSecond else { return }
            timelineGeometry.pixelsPerSecond = newValue
            scheduleWaveformRenderSync()
        }
    }
    /// The zoom and track-height scale the waveforms are drawn at. While the
    /// zoom or the track height is being changed, everything else follows at
    /// once but the waveforms already drawn are only stretched to their clip
    /// boxes; these catch up a tenth of a second after the change stops, and
    /// the waveforms are drawn again properly. (Redrawing every waveform on
    /// each step of the control was what made those changes stutter.)
    @Published public private(set) var waveformRenderPixelsPerSecond: CGFloat = 80.0
    @Published public private(set) var waveformRenderTrackHeightScale: CGFloat = 1.0
    private var waveformRenderSyncTask: Task<Void, Never>?
    /// The timeline seconds waveforms are drawn for (see `DrawWindowState`).
    public let waveformDrawWindow = DrawWindowState()
    /// The selected automation dots, of every track and the master.
    public let automationSelection = AutomationSelection()
    /// Width of the visible timeline in points, kept up to date by the arranger.
    public var timelineViewportWidth: CGFloat = 1200 {
        didSet {
            if timelineViewportWidth != oldValue { refreshDrawWindow(force: true) }
        }
    }
    /// Where the timeline is scrolled to, kept in its own object: it changes
    /// with every scroll step, and publishing it from here would redraw every
    /// track header and lane each time.
    public let timelineScroll = TimelineScrollPosition()
    public var timelineScrollTime: Double {
        get { timelineScroll.time }
        set {
            guard timelineScroll.time != newValue else { return }
            timelineScroll.time = newValue
            refreshDrawWindow()
            timelineScroll.onChange?(newValue)
        }
    }
    @Published public var punchRange = PunchRangeDocument()
    /// The chord track under the ruler; nil until it is first shown.
    @Published public internal(set) var chordTrack: ChordTrack?
    /// Hiding the row keeps its chords.
    @Published public internal(set) var showsChordTrack = false
    /// The chord track while its row is shown.
    public var visibleChordTrack: ChordTrack? { showsChordTrack ? chordTrack : nil }
    /// The tempo track's row under the ruler.
    @Published public var showsTempoTrack = false
    @Published public var songRange = SongRangeDocument() {
        didSet { audioEngine.songEndTime = songEndTime }
    }
    @Published public private(set) var scrollRestoreRevision: Int = 0
    @Published public var isRestoringScrollPosition: Bool = false
    @Published public var showsBeats: Bool = true
    /// Overdub or replace for MIDI recordings (kept for the user, like snap).
    @Published public var midiRecordMode: MIDIRecordMode =
        MIDIRecordMode(rawValue: UserDefaults.standard.string(forKey: "MyDAW.midiRecordMode") ?? "") ?? .overdub {
        didSet {
            UserDefaults.standard.set(midiRecordMode.rawValue, forKey: "MyDAW.midiRecordMode")
            audioEngine.midiRecordMode = midiRecordMode
        }
    }
    @Published public var snapToGrid: Bool = UserDefaults.standard.object(forKey: "MyDAW.snapToGrid") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(snapToGrid, forKey: "MyDAW.snapToGrid")
        }
    }
    /// Whether the view follows the playhead while playing or recording.
    @Published public var autoScrollEnabled: Bool = UserDefaults.standard.object(forKey: "MyDAW.autoScroll") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(autoScrollEnabled, forKey: "MyDAW.autoScroll")
        }
    }
    /// Rollback recording: a normal (non-punch) recording starts playing
    /// `recordRollbackBars` bars before the playhead and records from the
    /// playhead on, so the take starts where the playhead was.
    @Published public var recordRollbackEnabled: Bool = UserDefaults.standard.bool(forKey: "MyDAW.recordRollback") {
        didSet {
            UserDefaults.standard.set(recordRollbackEnabled, forKey: "MyDAW.recordRollback")
        }
    }
    public static let recordRollbackBarsRange = 1...16
    @Published public var recordRollbackBars: Int = UserDefaults.standard.object(forKey: "MyDAW.recordRollbackBars") as? Int ?? 2 {
        didSet {
            UserDefaults.standard.set(recordRollbackBars, forKey: "MyDAW.recordRollbackBars")
        }
    }
    @Published public var pluginManager: PluginManager
    @Published public private(set) var startupLog: [String] = [String(localized: "Starting MyDAW...")]
    @Published public private(set) var isShowingStartupLog = true
    @Published public var isShowingMasterExportDialog = false
    @Published public var isExportingMasterMix = false
    /// While the recordings are being optimized: external commands must not
    /// change the clips meanwhile.
    private(set) var isOptimizingRecordings = false
    @Published public var masterExportCompleted = false
    @Published public var masterExportError: String?
    /// What the running export is doing, and how far (0...1).
    @Published public private(set) var masterExportStage: MasterExportStage = .capturing
    @Published public private(set) var masterExportProgress: Double = 0.0
    /// The format chosen in the export dialog; saved with the project.
    @Published public var masterExportSettings = ExportSettings()
    /// The export file name without extension, as edited in the dialog.
    @Published public var masterExportBaseName = ""
    /// The folder the export goes to (nil: the project folder).
    @Published public private(set) var masterExportFolderURL: URL?
    @Published public private(set) var saveConfirmationMessage: String?
    @Published public private(set) var isProjectOpen = false
    /// The master export's file name as last chosen; saved with the project.
    public var masterExportFileName: String?
    /// True when the project has its own saved export format.
    private var hasSavedMasterExportSettings = false
    /// Length (0: none) and shape (`.auto`: worked out from what the fade
    /// crosses) of the fades added automatically. Saved with the project.
    @Published public var fadeSettings = ClipFadeSettings()
    private var masterExportTask: Task<Void, Never>?
    private var saveConfirmationTask: Task<Void, Never>?
    private var autosave: AutosaveController?
    let session = SessionLog()
    /// What an abnormal end left, until the user has answered the report.
    private var pendingRecovery: SessionRecord?
    /// A file opened meanwhile, to be opened after the answer.
    private var urlToOpenAfterRecovery: URL?
    /// When a project being opened counts as open (`updateSessionActivity`).
    private var sessionSettlesAt: Double?
    @Published public private(set) var canUndo = false
    @Published public private(set) var canRedo = false
    public static let minimumPixelsPerSecond: CGFloat = 5.0
    /// About one sample per point at 48 kHz.
    public static let maximumPixelsPerSecond: CGFloat = 51200.0
    public static let maximumWaveformVerticalScale: CGFloat = 256.0

    @Published public var waveformVerticalScale: CGFloat = 1.0 {
        didSet {
            let clamped = min(Self.maximumWaveformVerticalScale, max(1.0, waveformVerticalScale))
            if clamped != waveformVerticalScale {
                waveformVerticalScale = clamped
            }
        }
    }
    public var trackHeightScale: CGFloat {
        get { timelineGeometry.trackHeightScale }
        set {
            let clamped = min(Self.maximumTrackHeightScale, max(Self.minimumTrackHeightScale, newValue))
            guard clamped != timelineGeometry.trackHeightScale else { return }
            timelineGeometry.trackHeightScale = clamped
            scheduleWaveformRenderSync()
        }
    }
    /// The smallest scale still shows a standard track's name.
    public static let minimumTrackHeightScale: CGFloat =
        TrackHeaderView.minimumRowHeight / AudioTrack.defaultTrackHeight
    /// The smallest scale that still shows a standard track's buttons; a
    /// double-click on the track height slider returns to it.
    public static let controlsTrackHeightScale: CGFloat =
        TrackHeaderView.controlsRowHeight / AudioTrack.defaultTrackHeight
    public static let maximumTrackHeightScale: CGFloat = 3.0

    /// Live preview of a waveform-scale change: while the control moves,
    /// the waveforms already drawn are only stretched (cheap for the GPU); a
    /// tenth of a second after it stops, the real value is set and they are
    /// drawn again properly.
    public let waveformScalePreview = PreviewScale()
    private var previewCommitTask: Task<Void, Never>?
    private static let previewCommitDelay: UInt64 = 100_000_000

    /// Waveform vertical scale from a continuous control.
    public func previewWaveformVerticalScale(_ value: CGFloat) {
        let target = min(Self.maximumWaveformVerticalScale, max(1.0, value))
        waveformScalePreview.show(target: target, scale: target / waveformVerticalScale)
        schedulePreviewCommit()
    }

    private func schedulePreviewCommit() {
        previewCommitTask?.cancel()
        previewCommitTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.previewCommitDelay)
            guard !Task.isCancelled else { return }
            self?.commitPreviews()
        }
    }

    /// Sets the previewed value and drops the stretching in the same pass,
    /// so the next frame shows the properly drawn result.
    private func commitPreviews() {
        if let target = waveformScalePreview.target {
            waveformVerticalScale = target
            waveformScalePreview.clear()
        }
    }

    /// Sets the all-tracks height scale from the user's controls. Any change
    /// first returns manually resized tracks to the standard height, so every
    /// track follows the scale from the same size.
    public func setTrackHeightScale(_ scale: CGFloat) {
        for track in tracks where track.trackHeight != track.defaultHeight {
            track.trackHeight = track.defaultHeight
        }
        trackHeightScale = scale
    }

    /// Set by the arranger: sets the track height scale (as
    /// `setTrackHeightScale`) while keeping the current track where it is on
    /// screen.
    public var trackHeightZoomAroundCurrentTrack: ((CGFloat) -> Void)?

    /// Track height scale from the slider: scales around the current track.
    public func zoomTrackHeightAroundCurrentTrack(_ scale: CGFloat) {
        if let zoom = trackHeightZoomAroundCurrentTrack {
            zoom(scale)
        } else {
            setTrackHeightScale(scale)
        }
    }

    @Published public var currentProjectURL: URL?
    public private(set) var projectFolderURL: URL?

    /// The open project's file name without `.mydaw`, shown in the title bar.
    public var openProjectName: String? {
        guard isProjectOpen else { return nil }
        return currentProjectURL?.deletingPathExtension().lastPathComponent
    }

    /// The range the export dialog opens with: the punch range while P is
    /// on, else the song start / end flags, else 0 to the end of the last
    /// clip.
    public var masterExportDefaultRange: (start: Double, end: Double) {
        if punchRange.enabled {
            return (tempoMap.seconds(atBeat: punchRange.startBeat), tempoMap.seconds(atBeat: punchRange.endBeat))
        }
        return (songStartTime ?? 0.0, songEndTime ?? audioContentEndTime)
    }

    /// Where the last clip ends, audio or MIDI (the export's default end).
    /// Takes do not count unless their S is on: only then are they in the mix.
    public var audioContentEndTime: Double {
        let map = tempoMap
        return max(
            tracks
                .filter { $0.kind != .take }
                .flatMap { $0.playedClips }
                .map { $0.startTime + $0.duration }
                .max() ?? 0.0,
            tracks
                .flatMap { $0.midiClips }
                .map { map.seconds(atTick: $0.endTick) }
                .max() ?? 0.0
        )
    }

    /// The range shared by the punch and the repeat.
    public func setPunchRange(startBeat: Double, endBeat: Double) {
        let lower = max(0.0, min(startBeat, endBeat))
        let upper = max(lower + 1.0, max(startBeat, endBeat))
        punchRange = PunchRangeDocument(
            startBeat: lower,
            endBeat: upper,
            enabled: punchRange.enabled,
            repeats: punchRange.repeats
        )
        applyRepeatRange()
    }

    public func setPunchStartBeat(_ startBeat: Double) {
        setPunchRange(startBeat: startBeat, endBeat: punchRange.endBeat)
    }

    public func setPunchEndBeat(_ endBeat: Double) {
        setPunchRange(startBeat: punchRange.startBeat, endBeat: endBeat)
    }

    /// Turning the punch on turns the repeat off.
    public func setPunchEnabled(_ enabled: Bool) {
        useRange(PunchRangeDocument(
            startBeat: punchRange.startBeat, endBeat: punchRange.endBeat,
            enabled: enabled, repeats: punchRange.repeats
        ))
    }

    /// Playback repeats the range (a recording does not). Turning it on turns
    /// the punch off.
    public func setRepeatEnabled(_ repeats: Bool) {
        useRange(PunchRangeDocument(
            startBeat: punchRange.startBeat, endBeat: punchRange.endBeat,
            enabled: punchRange.enabled && !repeats, repeats: repeats
        ), entering: repeats)
    }

    /// Turns the selected range into the one repeated, or punched. With the
    /// grid on it is widened to the beats around it.
    public func useTimeSelection(repeating: Bool) {
        guard !audioEngine.isRecordPass, let selection = timeSelection else { return }
        let range = widenedToGrid(selection.start..<selection.end)
        useRange(PunchRangeDocument(
            startBeat: tempoMap.beat(atSeconds: range.lowerBound),
            endBeat: tempoMap.beat(atSeconds: range.upperBound),
            enabled: !repeating, repeats: repeating
        ), entering: repeating)
    }

    private func useRange(_ range: PunchRangeDocument, entering: Bool = false) {
        punchRange = range
        audioEngine.setPunchRange(
            startTime: tempoMap.seconds(atBeat: range.startBeat),
            endTime: tempoMap.seconds(atBeat: range.endBeat),
            enabled: range.enabled
        )
        applyRepeatRange(entering: entering)
    }

    private func applyRepeatRange(entering: Bool = false) {
        // An edited file can hold an end before its start.
        audioEngine.setRepeatRange(
            punchRange.repeats && punchRange.startBeat < punchRange.endBeat
                ? punchRange.startBeat..<punchRange.endBeat : nil,
            entering: entering
        )
    }

    /// Start and end moved outwards to the grid, when it is on.
    func widenedToGrid(_ range: Range<Double>) -> Range<Double> {
        guard snapToGrid else { return range }
        let map = tempoMap
        // A tenth of a tick beside a beat is on it.
        let first = map.ticks(atSeconds: range.lowerBound) + 0.1
        let last = map.ticks(atSeconds: range.upperBound) - 0.1
        let bar = map.bar(atTick: Int(saturating: first.rounded(.down)))
        let unit = bar.meter.ticksPerBeat
        let start = bar.startTick + max(0, Int(saturating: first.rounded(.down)) - bar.startTick) / unit * unit
        let end = map.beat(atOrAfterTick: max(start + 1, Int(saturating: last.rounded(.up)))).tick
        return map.seconds(atTick: start)..<map.seconds(atTick: end)
    }

    // MARK: Song start / end flags

    /// Smallest distance kept between the start and end flags, in beats.
    public static let minimumSongLengthBeats = 1.0

    /// The song's tempos and time signatures.
    var tempoMap: TempoMap { audioEngine.tempoMap }

    public var songStartTime: Double? {
        songRange.startBeat.map { tempoMap.seconds(atBeat: $0) }
    }

    public var songEndTime: Double? {
        songRange.endBeat.map { tempoMap.seconds(atBeat: $0) }
    }

    /// Whether a start flag may go at `time` (it must stay before the end flag).
    public func canPlaceSongStart(at time: Double) -> Bool {
        guard let endBeat = songRange.endBeat else { return true }
        return tempoMap.beat(atSeconds: time) <= endBeat - Self.minimumSongLengthBeats
    }

    /// Whether an end flag may go at `time` (it must stay after the start flag).
    public func canPlaceSongEnd(at time: Double) -> Bool {
        let startBeat = songRange.startBeat ?? 0.0
        return tempoMap.beat(atSeconds: time) >= startBeat + Self.minimumSongLengthBeats
    }

    /// Places (or with nil removes) the start flag, kept before the end flag.
    public func setSongStart(time: Double?) {
        let beat = time.map { t -> Double in
            let requested = max(0.0, tempoMap.beat(atSeconds: t))
            guard let endBeat = songRange.endBeat else { return requested }
            return max(0.0, min(requested, endBeat - Self.minimumSongLengthBeats))
        }
        songRange = SongRangeDocument(startBeat: beat, endBeat: songRange.endBeat)
    }

    /// Places (or with nil removes) the end flag, kept after the start flag.
    public func setSongEnd(time: Double?) {
        let beat = time.map { t -> Double in
            let lowest = (songRange.startBeat ?? 0.0) + Self.minimumSongLengthBeats
            return max(lowest, tempoMap.beat(atSeconds: t))
        }
        songRange = SongRangeDocument(startBeat: songRange.startBeat, endBeat: beat)
    }

    /// Starts (or pauses) playback, or recording on armed tracks, with the
    /// punch range and song end in seconds at the current tempo.
    /// `onRecordingStartFailed` gets the reason instead of an alert
    /// (external control).
    public func toggleTransport(recordArmedTracks: Bool, onRecordingStartFailed: ((String) -> Void)? = nil) {
        recordingStartFailureHandler = onRecordingStartFailed
        audioEngine.setPunchRange(
            startTime: tempoMap.seconds(atBeat: punchRange.startBeat),
            endTime: tempoMap.seconds(atBeat: punchRange.endBeat),
            enabled: punchRange.enabled
        )
        audioEngine.songEndTime = songEndTime
        // Bars as on the ruler before the playhead.
        if recordRollbackEnabled {
            let time = audioEngine.currentTime
            let start = tempoMap.ticks(tempoMap.ticks(atSeconds: time), movedByBars: -recordRollbackBars)
            audioEngine.recordRollbackDuration = time - tempoMap.seconds(atTick: start)
        } else {
            audioEngine.recordRollbackDuration = 0.0
        }
        audioEngine.startPlayOrRecord(
            tracks: tracks,
            fxChannels: fxChannels,
            recordArmedTracks: recordArmedTracks
        )
    }

    /// Returns to the start flag, or to 0 when already on the flag, before
    /// it, or when there is none.
    public func rewindToSongStart() {
        let target: Double
        if let start = songStartTime, audioEngine.currentTime > start + 0.001 {
            target = start
        } else {
            target = 0.0
        }
        audioEngine.rewind(tracks: tracks, to: target)
        // Keep the flag a little in from the left edge.
        timelineScrollTime = max(0.0, target - Double(40.0 / max(0.001, pixelsPerSecond)))
    }

    public let audioEngine: AudioEngineManager
    public let deviceManager: AudioDeviceManager

    let defaultColors: [Color] = [
        Color(red: 0.20, green: 0.60, blue: 1.00), // Azure
        Color(red: 0.25, green: 0.85, blue: 0.60), // Emerald
        Color(red: 1.00, green: 0.65, blue: 0.15), // Amber
        Color(red: 0.90, green: 0.35, blue: 0.45), // Coral
        Color(red: 0.70, green: 0.45, blue: 0.95), // Purple
        Color(red: 0.35, green: 0.80, blue: 0.95), // Cyan
    ]
    private var undoStack: [ClipEditSnapshot] = []
    private var redoStack: [ClipEditSnapshot] = []
    private var activeClipEditSnapshot: ClipEditSnapshot?
    /// While above zero, endClipEdit keeps the edit open: an external
    /// `batch` makes all its edits one Undo step.
    var clipEditHoldDepth = 0
    /// Undo steps recorded so far (an external `batch` checks it).
    var undoStepCount: Int { undoStack.count }
    private var transportStateObservation: AnyCancellable?
    var recordingStartFailureHandler: ((String) -> Void)?
    /// While quitting or restarting, a message must be shown before going on.
    private var showsMessagesAtOnce = false

    public init(audioEngine: AudioEngineManager? = nil, deviceManager: AudioDeviceManager? = nil, pluginManager: PluginManager? = nil) {
        let deviceManager = deviceManager ?? AudioDeviceManager()
        self.deviceManager = deviceManager
        let launch = Self.launchArguments()
        launchProjectPath = launch.projectPath
        launchAutosavePath = launch.autosavePath
        launchSampleRate = launch.sampleRate
        // The engine must be bound to its devices, at the launch project's
        // sample rate, before it first starts.
        self.audioEngine = audioEngine ?? AudioEngineManager(
            inputDeviceID: deviceManager.selectedInputDeviceID,
            outputDeviceID: deviceManager.selectedOutputDeviceID,
            sampleRate: launch.sampleRate
        )
        self.pluginManager = pluginManager ?? PluginManager()

        if self.audioEngine.applyAudioDevices(
            inputDeviceID: self.deviceManager.selectedInputDeviceID,
            outputDeviceID: self.deviceManager.selectedOutputDeviceID
        ) {
            self.deviceManager.persistSelectedDevices()
        }

        if audioEngine == nil {
            self.deviceManager.restoreSavedBufferFrameSize()
            self.audioEngine.applyInputBufferFrameSize(self.deviceManager.bufferFrameSize)
        }

        setupPeakObserver()
        // Menu items enabled by transport state observe this object only, so
        // a stop that nothing else reports (the song end flag) must reach them.
        transportStateObservation = Publishers.CombineLatest3(
            self.audioEngine.$isPlaying.removeDuplicates(),
            self.audioEngine.$isRecording.removeDuplicates(),
            self.audioEngine.$hasPendingRecording.removeDuplicates()
        )
        .dropFirst()
        .receive(on: RunLoop.main)
        .sink { [weak self] _ in
            self?.objectWillChange.send()
            self?.updateSessionActivity()
            self?.autosave?.saveIfDue()
        }
        // A recording is one undo step: undo takes its takes away again
        // (their files stay in Recordings).
        self.audioEngine.midiRecordMode = midiRecordMode
        self.pianoRoll.project = self
        self.audioEngine.onTakeRecorded = { [weak self] take in
            self?.soloRecordedTake(take)
        }
        self.audioEngine.onClipsRecorded = { [weak self] clips in
            self?.matchRecordedClips(clips)
        }
        self.audioEngine.onRecordingWillAddTakes = { [weak self] in
            self?.recordClipEdit()
        }
        self.audioEngine.onRecordingStartFailed = { [weak self] problem in
            guard let self else { return }
            let message: String
            switch problem {
            case .noInput:
                message = String(localized: "Recording could not start: the audio device has no input. Choose a device with an input in the settings.")
            case .cannotCreateFile(let reason):
                message = String(localized: "Recording could not start: no file could be made in the Recordings folder.\n\n\(self.audioEngine.recordingsDirectory.path + "\n" + reason)")
            case .missingInputs(let tracks):
                let shown = 10
                var lines = tracks.prefix(shown).map { "\($0.name): \(self.inputName(for: $0))" }
                if tracks.count > shown {
                    lines.append(String(localized: "and \(tracks.count - shown) more"))
                }
                message = String(localized: "Recording could not start: the audio device does not have the inputs set for these tracks. Choose their inputs again.\n\n\(lines.joined(separator: "\n"))")
            }
            if let handler = self.recordingStartFailureHandler {
                handler(message)
            } else {
                self.presentLater(message)
            }
        }
        self.audioEngine.onRecordingWriteFailed = { [weak self] in
            guard let self else { return }
            self.audioEngine.stop(tracks: self.tracks)
        }
        self.audioEngine.onRecordingIncomplete = { [weak self] in
            guard let self else { return }
            let message = String(localized: "The recording could not be written to the disk completely. Check the free space on the disk. What was written is on the track.")
            if self.showsMessagesAtOnce {
                self.presentProjectError(message)
            } else {
                self.presentLater(message)
            }
        }
        self.audioEngine.araTempoBridge.onPortTaken = { name in
            FloatingNotice.show(
                String(localized: "Another app is using the ARA bridge of \(name)."),
                String(localized: "\(name) may take the tempos of that app's song. Quit that app, then open the project again."))
        }
        self.audioEngine.onOfflineRenderStall = { [weak self] in self?.offlineRenderStalled(for: $0) }
        self.audioEngine.onOfflineRenderEnd = { [weak self] in self?.offlineRenderEnd($0) }
        self.audioEngine.onReturnToRepeatStart = { [weak self] in self?.revealPlayhead(at: $0) }
        self.audioEngine.onReachSongEnd = { [weak self] in
            guard let self else { return }
            self.audioEngine.stop(tracks: self.tracks)
        }

        // Add 2 initial tracks as default template
        addTrack(name: "Audio 1", mode: .stereo, isArmed: true)
        addTrack(name: "Audio 2", mode: .stereo, isArmed: false)
        startPluginDiscovery()
        autosave = AutosaveController(project: self)
        // A MyDAW relaunched by itself goes on where the other one was.
        if !CommandLine.arguments.contains("--parent-pid") {
            pendingRecovery = session.abandonedRecord()
        }
    }

    private func startPluginDiscovery() {
        pluginManager.discoverAvailablePlugins(
            onLog: { [weak self] message in
                self?.startupLog.append(message)
            },
            completion: { [weak self] in
                self?.isShowingStartupLog = false
                DispatchQueue.main.async {
                    NSApp.activate(ignoringOtherApps: true)
                    NSApp.windows.first(where: { $0.title.contains("MyDAW") })?
                        .makeKeyAndOrderFront(nil)
                }
            }
        )
    }

    private func makeClipEditSnapshot() -> ClipEditSnapshot {
        ClipEditSnapshot(
            clipsByTrack: tracks.reduce(into: [:]) { result, track in
                result[track.id] = track.clips.map { clip in
                    ClipSnapshot(
                        id: clip.id,
                        startTime: clip.startTime,
                        sourceStartTime: clip.sourceStartTime,
                        duration: clip.duration,
                        originalDuration: clip.originalDuration,
                        gainDB: clip.gainDB,
                        fadeInDuration: clip.fadeInDuration,
                        fadeOutDuration: clip.fadeOutDuration,
                        fadeInCurve: clip.fadeInCurve,
                        fadeOutCurve: clip.fadeOutCurve,
                        sourceTakeNumber: clip.sourceTakeNumber,
                        isMuted: clip.isMuted,
                        tempo: clip.tempo,
                        fileURL: clip.fileURL
                    )
                }
            },
            selectedClipIDs: tracks.reduce(into: [:]) { result, track in
                result[track.id] = track.selectedClipIDs
            },
            midiClipsByTrack: tracks.reduce(into: [:]) { result, track in
                result[track.id] = track.midiClips.map { clip in
                    MIDIClipSnapshot(
                        id: clip.id,
                        startTick: clip.startTick,
                        lengthTicks: clip.lengthTicks,
                        contentOffsetTicks: clip.contentOffsetTicks,
                        isMuted: clip.isMuted,
                        notes: clip.notes,
                        events: clip.events
                    )
                }
            },
            selectedMIDIClipIDs: tracks.reduce(into: [:]) { result, track in
                result[track.id] = track.selectedMIDIClipIDs
            },
            volumeAutomationByTrack: tracks.reduce(into: [:]) { result, track in
                result[track.id] = track.volumeAutomation
            },
            masterVolumeAutomation: audioEngine.masterAutomation.volumeAutomation,
            chords: chordTrack?.chords,
            tempoMap: tempoMap
        )
    }

    /// Edits taken back because recordings could not be converted.
    private(set) var takenBackEditCount = 0

    /// Between `beginClipEdit` and `endClipEdit`, as while a clip is dragged.
    var isEditingClips: Bool { activeClipEditSnapshot != nil }

    public func beginClipEdit() {
        guard activeClipEditSnapshot == nil else { return }
        // Its preview is of the clips as they are now.
        cancelStripSilence()
        closeClipPitch()
        noteRecordedTempos()
        activeClipEditSnapshot = makeClipEditSnapshot()
    }

    /// `keepingSeamsWithin`: sets of clips whose cuts into one another are
    /// wanted as they are. `keepingFadesOf`: clips whose fades, or having
    /// none, were chosen in this edit.
    func endClipEdit(keepingSeamsWithin sets: [[AudioClip]] = [], keepingFadesOf chosen: Set<UUID> = []) {
        guard clipEditHoldDepth == 0, var snapshot = activeClipEditSnapshot else { return }
        activeClipEditSnapshot = nil
        do {
            try refreshStretchedClips()
        } catch {
            // Taken back as a whole: the clips would be off the beat.
            takenBackEditCount += 1
            snapshot.restoresTempoMap = snapshot.tempoMap != tempoMap
            restoreClipEditSnapshot(snapshot)
            if !(error is CancellationError) {
                presentLater(String(localized: "The recordings could not be converted, so the change was taken back.\n\n\(error.localizedDescription)"))
            }
            return
        }
        settleFades(since: snapshot, except: sets.map { Set($0.map(\.id)) }, keepingFadesOf: chosen)
        // A press on a handle without moving it leaves the clips unchanged;
        // don't push an undo step for it.
        let current = makeClipEditSnapshot()
        snapshot.restoresTempoMap = snapshot.tempoMap != current.tempoMap
        guard snapshot.restoresTempoMap
            || snapshot.clipsByTrack != current.clipsByTrack
            || snapshot.midiClipsByTrack != current.midiClipsByTrack
            || snapshot.volumeAutomationByTrack != current.volumeAutomationByTrack
            || snapshot.masterVolumeAutomation != current.masterVolumeAutomation
            || snapshot.chords != current.chords else { return }
        undoStack.append(snapshot)
        redoStack.removeAll()
        updateHistoryAvailability()
    }

    /// One end of a clip.
    private struct ClipEdge: Hashable {
        let clipID: UUID
        let atStart: Bool
    }

    /// The automatic part of an edit, in its undo step: gives the edges that
    /// need one a fade, then fixes the shape of every fade. Neither changes a
    /// fade that was there: once a clip has a fade, moving clips keeps it.
    private func settleFades(since snapshot: ClipEditSnapshot, except wanted: [Set<UUID>], keepingFadesOf chosen: Set<UUID>) {
        let current = makeClipEditSnapshot()
        let changed = tracks.filter { snapshot.clipsByTrack[$0.id] ?? [] != current.clipsByTrack[$0.id] ?? [] }
        guard !changed.isEmpty else { return }
        var moved: [UUID: Set<UUID>] = [:]
        var deleted: Set<UUID> = []
        // A new tempo shifts clips without the user moving any.
        if snapshot.tempoMap == current.tempoMap {
            deleted = Set(snapshot.clipsByTrack.values.joined().map(\.id))
                .subtracting(current.clipsByTrack.values.joined().map(\.id))
            for track in changed {
                moved[track.id] = movedClips(in: current.clipsByTrack[track.id] ?? [], on: track.id, since: snapshot)
            }
        }
        var (added, continuous) = addSeamFades(on: changed, from: snapshot, to: current, moved: moved, except: wanted, keepingFadesOf: chosen)
        for track in changed {
            added.formUnion(addFarEdgeFades(on: track, moved: moved[track.id] ?? [], since: snapshot))
            added.formUnion(addBaredEdgeFades(
                on: track, moved: moved.values.reduce(into: []) { $0.formUnion($1) }, deleted: deleted,
                keepingFadesOf: chosen, since: snapshot))
        }
        let settled = settlePitchSeams(on: changed, since: snapshot)
        added.formUnion(settled.added)
        continuous.formUnion(settled.continuous)
        fixFadeShapes(on: changed, since: snapshot, added: added, continuous: continuous)
    }

    /// The clips that play at another place than before the edit. The pieces
    /// of a split, and a trimmed clip, still play where they did.
    private func movedClips(in clips: [ClipSnapshot], on trackID: UUID, since snapshot: ClipEditSnapshot) -> Set<UUID> {
        func origin(_ clip: ClipSnapshot) -> Double { clip.startTime - clip.sourceStartTime }
        let before = snapshot.clipsByTrack.flatMap { track, clips in clips.map { (track: track, clip: $0) } }
        return Set(clips.filter { clip in
            if let old = before.first(where: { $0.clip.id == clip.id }) {
                return old.track != trackID
                    || abs(old.clip.startTime - clip.startTime) > 1e-6 && abs(origin(old.clip) - origin(clip)) > 1e-6
            }
            return !before.contains { $0.clip.fileURL == clip.fileURL && abs(origin($0.clip) - origin(clip)) < 1e-5 }
        }.map(\.id))
    }

    /// Gives the clip edges that came to lie inside another clip through this
    /// edit a short crossfade, unless they have a fade: a hard cut can click.
    /// Returns them, and those where the sound goes on unchanged across the edge.
    private func addSeamFades(
        on changed: [AudioTrack], from snapshot: ClipEditSnapshot, to current: ClipEditSnapshot,
        moved: [UUID: Set<UUID>], except wanted: [Set<UUID>], keepingFadesOf chosen: Set<UUID>
    ) -> (added: Set<ClipEdge>, continuous: Set<ClipEdge>) {
        var found: [(track: AudioTrack, clip: AudioClip, seam: ClipSeam)] = []
        for track in changed {
            let before = snapshot.clipsByTrack[track.id] ?? []
            let after = current.clipsByTrack[track.id] ?? []
            guard after.count > 1 else { continue }
            let seams = ClipLayering.seamsNeedingFade(
                before: before.map(\.seamSource), after: after.map(\.seamSource),
                wanted: wanted.map { set in after.filter { set.contains($0.id) }.map(\.seamSource) },
                moved: moved[track.id] ?? [])
            for seam in seams where !chosen.contains(seam.clipID) {
                if let clip = track.clips.first(where: { $0.id == seam.clipID }) { found.append((track, clip, seam)) }
            }
        }
        var added: Set<ClipEdge> = []
        var continuous: Set<ClipEdge> = []
        for (track, clip, seam) in found {
            let other = seam.atStart ? clip.fadeOutDuration : clip.fadeInDuration
            let length = min(fadeSettings.duration(atStart: seam.atStart), clip.duration - other)
            guard length > 0 else { continue }
            added.insert(ClipEdge(clipID: clip.id, atStart: seam.atStart))
            // Clips that go together in a group fade alike.
            let together = Set(groupClips(of: clip, on: track).map(\.clip.id))
            if found.allSatisfy({
                $0.seam.isContinuous || $0.seam.atStart != seam.atStart || !together.contains($0.clip.id)
            }) {
                continuous.insert(ClipEdge(clipID: clip.id, atStart: seam.atStart))
            }
            if seam.atStart {
                clip.setFadeInDuration(length)
            } else {
                clip.setFadeOutDuration(length)
            }
        }
        return (added, continuous)
    }

    /// A clip moved onto another one for the first time also gets a fade at
    /// an edge that lies over nothing: a piece cut out of a recording and
    /// shifted a little would otherwise break off there. Returns those edges.
    private func addFarEdgeFades(on track: AudioTrack, moved: Set<UUID>, since snapshot: ClipEditSnapshot) -> Set<ClipEdge> {
        var added: Set<ClipEdge> = []
        let tolerance = 1e-6
        func overlapping(_ span: ClipLayerSpan, in spans: [ClipLayerSpan]) -> Set<UUID> {
            Set(spans.filter {
                $0.id != span.id && !$0.isMuted && $0.start < span.end - tolerance && $0.end > span.start + tolerance
            }.map(\.id))
        }
        let spans = ClipLayering.spans(for: track.clips)
        let before = (snapshot.clipsByTrack[track.id] ?? []).map(\.seamSource.span)
        for clip in track.clips where moved.contains(clip.id) && !clip.isMuted {
            guard let span = spans.first(where: { $0.id == clip.id }) else { continue }
            let known = before.first { $0.id == clip.id }.map { overlapping($0, in: before) } ?? []
            guard !overlapping(span, in: spans).subtracting(known).isEmpty else { continue }
            for atStart in [true, false] where (atStart ? clip.fadeInDuration : clip.fadeOutDuration) == 0 {
                let edge = atStart ? span.start : span.end
                // Inside or against another clip: a seam, or the sound goes on.
                guard !spans.contains(where: {
                    $0.id != clip.id && !$0.isMuted && $0.start <= edge + tolerance && $0.end >= edge - tolerance
                }) else { continue }
                let other = atStart ? clip.fadeOutDuration : clip.fadeInDuration
                let length = min(fadeSettings.duration(atStart: atStart), clip.duration - other)
                guard length > 0 else { continue }
                added.insert(ClipEdge(clipID: clip.id, atStart: atStart))
                if atStart {
                    clip.setFadeInDuration(length)
                } else {
                    clip.setFadeOutDuration(length)
                }
            }
        }
        return added
    }

    /// Moving a clip away from one it touched, or deleting it, leaves edges with nothing next
    /// to them any more, where the sound breaks off: they get a fade, on the
    /// clip that stayed as well as on the moved one. So does the edge of a
    /// clip that stayed and was under that one, and what is left of a clip
    /// after a range was deleted from it. The beginning and the end of a
    /// recording are no such breaks. Returns those edges.
    private func addBaredEdgeFades(
        on track: AudioTrack, moved: Set<UUID>, deleted: Set<UUID>, keepingFadesOf chosen: Set<UUID>, since snapshot: ClipEditSnapshot
    ) -> Set<ClipEdge> {
        let gone = moved.union(deleted)
        guard !gone.isEmpty else { return [] }
        var added: Set<ClipEdge> = []
        let tolerance = 1e-6
        let spans = ClipLayering.spans(for: track.clips)
        for clip in track.clips where !clip.isMuted && !chosen.contains(clip.id) {
            guard let span = spans.first(where: { $0.id == clip.id }) else { continue }
            var lane: [ClipLayerSpan] = []
            var old = span
            /// The clip this one is a piece of, cut in this edit.
            var whole: ClipLayerSpan?
            if let clips = snapshot.clipsByTrack.values.first(where: { $0.contains { $0.id == clip.id } }) {
                lane = clips.map(\.seamSource.span)
                old = lane.first { $0.id == clip.id } ?? span
            } else {
                let clips = (snapshot.clipsByTrack[track.id] ?? []).map(\.seamSource)
                whole = clips.first {
                    deleted.contains($0.span.id) && $0.fileURL == clip.fileURL
                        && abs($0.origin - (clip.startTime - clip.sourceStartTime)) < 1e-5
                        && $0.span.start <= span.start + tolerance && $0.span.end >= span.end - tolerance
                }?.span
                guard whole != nil else { continue }
                lane = clips.map(\.span)
            }
            let hasMoved = moved.contains(clip.id)
            for atStart in [true, false] where (atStart ? clip.fadeInDuration : clip.fadeOutDuration) == 0 {
                let isCut = atStart
                    ? clip.sourceStartTime > 0.001
                    : clip.sourceStartTime + clip.duration < clip.originalDuration - 0.001
                let edge = atStart ? span.start : span.end
                guard isCut, !spans.contains(where: {
                    $0.id != clip.id && !$0.isMuted && $0.start <= edge + tolerance && $0.end >= edge - tolerance
                }) else { continue }
                let oldEdge = atStart ? old.start : old.end
                let wasInside = whole.map { $0.start < oldEdge - tolerance && $0.end > oldEdge + tolerance } ?? false
                let wasJoined = wasInside || lane.contains { other in
                    guard other.id != clip.id, other.id != whole?.id, !other.isMuted,
                          hasMoved || gone.contains(other.id) else { return false }
                    return abs((atStart ? other.end : other.start) - oldEdge) <= tolerance
                        || !hasMoved && other.start < oldEdge && other.end > oldEdge
                }
                guard wasJoined else { continue }
                let other = atStart ? clip.fadeOutDuration : clip.fadeInDuration
                let length = min(fadeSettings.duration(atStart: atStart), clip.duration - other)
                guard length > 0 else { continue }
                added.insert(ClipEdge(clipID: clip.id, atStart: atStart))
                if atStart {
                    clip.setFadeInDuration(length)
                } else {
                    clip.setFadeOutDuration(length)
                }
            }
        }
        return added
    }

    /// A place where two pieces of a split meet, and what the edit means for it.
    private struct PitchSeam {
        enum Kind {
            /// Cross the two: the neighbour is drawn out under or over the changed clip.
            case join
            /// Short fades against each other, where the neighbour cannot be drawn out.
            case butt
            /// Take a crossfade, or such short fades, away again.
            case part, unfade
        }
        let first: AudioClip
        let second: AudioClip
        var kind = Kind.join
        let isFirstUpper: Bool
        /// The neighbour of the clip that was changed is the one drawn out or
        /// back, with the clips that go together with it in a group.
        let isFirstNeighbour: Bool
        var neighbours: [(track: AudioTrack, clip: AudioClip)]
        var length = 0.0
        /// The neighbour's edge, without the part drawn out.
        var place = 0.0
    }

    /// Where two pieces of a split meet, the sound goes on. Once the pitch or
    /// the gain of one is changed it no longer does. The other piece is then drawn out
    /// under or over the changed one by the length of a fade, and the upper
    /// one of the two gets that fade: a crossfade. (Fades on both sides of the
    /// seam would leave a gap.) When the sound goes on again, all that is
    /// taken back, or the level would change there for nothing. Returns the
    /// edges that got a fade, and those of them where only the level changes:
    /// equal power would add a bump there.
    private func settlePitchSeams(
        on changed: [AudioTrack], since snapshot: ClipEditSnapshot
    ) -> (added: Set<ClipEdge>, continuous: Set<ClipEdge>) {
        var added: Set<ClipEdge> = []
        var continuous: Set<ClipEdge> = []
        func addFade(to clip: AudioClip, atStart: Bool, length: Double) {
            guard length > 0 else { return }
            if atStart { clip.setFadeInDuration(length) } else { clip.setFadeOutDuration(length) }
            added.insert(ClipEdge(clipID: clip.id, atStart: atStart))
        }
        func removeFade(of clip: AudioClip, atStart: Bool) {
            if atStart {
                clip.setFadeInDuration(0)
                clip.fadeInCurve = .auto
            } else {
                clip.setFadeOutDuration(0)
                clip.fadeOutCurve = .auto
            }
        }
        func setNeighbours(of seam: PitchSeam, to edge: Double) {
            for (_, clip) in seam.neighbours {
                if seam.isFirstNeighbour {
                    clip.setTrim(startTime: clip.startTime, sourceStartTime: clip.sourceStartTime, duration: edge - clip.startTime)
                } else {
                    let end = clip.startTime + clip.duration
                    clip.setTrim(startTime: edge, sourceStartTime: clip.sourceStartTime + (edge - clip.startTime), duration: end - edge)
                }
            }
        }
        // All are found first: the clips of a group are drawn out together, once.
        for seam in changed.flatMap({ pitchSeams(on: $0, since: snapshot) }) {
            let (first, second) = (seam.first, seam.second)
            let upper = seam.isFirstUpper ? first : second
            switch seam.kind {
            case .join:
                setNeighbours(of: seam, to: seam.place + (seam.isFirstNeighbour ? seam.length : -seam.length))
                addFade(to: upper, atStart: !seam.isFirstUpper, length: seam.length)
                if Self.playsOn(first, second) {
                    continuous.insert(ClipEdge(clipID: upper.id, atStart: !seam.isFirstUpper))
                }
            case .butt:
                if first.fadeOutDuration == 0 {
                    addFade(to: first, atStart: false, length: min(fadeSettings.duration(atStart: false), first.duration - first.fadeInDuration))
                }
                if second.fadeInDuration == 0 {
                    addFade(to: second, atStart: true, length: min(fadeSettings.duration(atStart: true), second.duration - second.fadeOutDuration))
                }
            case .part:
                setNeighbours(of: seam, to: seam.place)
                removeFade(of: upper, atStart: !seam.isFirstUpper)
            case .unfade:
                removeFade(of: first, atStart: false)
                removeFade(of: second, atStart: true)
            }
        }
        return (added, continuous)
    }

    /// Whether two clips play the same file at the same place on the
    /// timeline, as the pieces of a split do.
    static func playsOn(_ first: AudioClip, _ second: AudioClip) -> Bool {
        first.fileURL == second.fileURL
            && abs((first.startTime - first.sourceStartTime) - (second.startTime - second.sourceStartTime)) < 1e-5
    }

    private func pitchSeams(on track: AudioTrack, since snapshot: ClipEditSnapshot) -> [PitchSeam] {
        let before = Dictionary((snapshot.clipsByTrack[track.id] ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let changed = Set(track.clips.filter { clip in
            before[clip.id].map { $0.tempo?.pitch != clip.tempo?.pitch || $0.tempo?.ara != clip.tempo?.ara || $0.gainDB != clip.gainDB } ?? false
        }.map(\.id))
        guard !changed.isEmpty else { return [] }
        func goesOn(_ first: AudioClip, _ second: AudioClip) -> Bool {
            Self.playsOn(first, second) && first.gainDB == second.gainDB
        }
        var found: [PitchSeam] = []
        for (secondLayer, second) in track.clips.enumerated() {
            for (firstLayer, first) in track.clips.enumerated() {
                let isFirstChanged = changed.contains(first.id), isSecondChanged = changed.contains(second.id)
                guard first !== second, !first.isMuted, !second.isMuted, isFirstChanged || isSecondChanged,
                      first.startTime < second.startTime,
                      first.startTime + first.duration < second.startTime + second.duration,
                      let oldFirst = before[first.id], let oldSecond = before[second.id] else { continue }
                let wentOn = oldFirst.fileURL == oldSecond.fileURL && oldFirst.gainDB == oldSecond.gainDB
                    && abs((oldFirst.startTime - oldFirst.sourceStartTime) - (oldSecond.startTime - oldSecond.sourceStartTime)) < 1e-5
                let goesOnNow = goesOn(first, second)
                guard wentOn != goesOnNow else { continue }

                let isFirstUpper = firstLayer > secondLayer
                let isFirstNeighbour = isFirstChanged != isSecondChanged ? isSecondChanged : !isFirstUpper
                let (changedClip, neighbour) = isFirstNeighbour ? (second, first) : (first, second)
                var seam = PitchSeam(
                    first: first, second: second, isFirstUpper: isFirstUpper, isFirstNeighbour: isFirstNeighbour,
                    neighbours: groupClips(of: neighbour, on: track).map { (track: $0.track, clip: $0.clip) })
                let firstEnd = first.startTime + first.duration
                let overlap = firstEnd - second.startTime
                let wanted = fadeSettings.duration(atStart: !isFirstUpper)
                if abs(overlap) < 1e-6 {
                    seam.place = second.startTime
                    if goesOnNow {
                        guard abs(first.fadeOutDuration - fadeSettings.duration(atStart: false)) < 1e-6,
                              abs(second.fadeInDuration - fadeSettings.duration(atStart: true)) < 1e-6 else { continue }
                        seam.kind = .unfade
                    } else {
                        // Across a changed clip shorter than two fades, half of it each.
                        let otherFade = isFirstNeighbour ? changedClip.fadeOutDuration : changedClip.fadeInDuration
                        seam.length = min(wanted, changedClip.duration / 2, changedClip.duration - otherFade)
                        for (_, clip) in seam.neighbours {
                            if !isFirstNeighbour {
                                seam.length = min(seam.length, clip.sourceStartTime)
                            } else if clip.originalDuration > 0 {
                                seam.length = min(seam.length, clip.originalDuration - clip.sourceStartTime - clip.duration)
                            }
                        }
                        // A fade set by hand stays as it is.
                        if first.fadeOutDuration != 0 || second.fadeInDuration != 0 || seam.length < 1e-5 { seam.kind = .butt }
                    }
                } else {
                    // Only a crossfade as made here, not one laid out by hand.
                    let upperFade = isFirstUpper ? first.fadeOutDuration : second.fadeInDuration
                    let lowerFade = isFirstUpper ? second.fadeInDuration : first.fadeOutDuration
                    if !goesOnNow, overlap > 0, upperFade == 0, lowerFade == 0 {
                        // Drawn out already, with its group: only the fade is missing.
                        seam.neighbours = []
                        seam.length = min(overlap, wanted)
                    } else if goesOnNow, overlap > 0, abs(overlap - upperFade) < 1e-6, lowerFade == 0, overlap <= wanted + 1e-6 {
                        seam.kind = .part
                        seam.length = overlap
                        seam.place = isFirstNeighbour ? second.startTime : firstEnd
                        // Not while another track of the group still crosses
                        // there: a plug-in edits the clip of one track only.
                        let changedClips = groupClips(of: changedClip, on: track)
                        if changedClips.contains(where: { other in
                            seam.neighbours.contains { $0.track === other.track && !goesOn(other.clip, $0.clip) }
                        }) { seam.neighbours = [] }
                    } else {
                        continue
                    }
                }
                found.append(seam)
            }
        }
        return found
    }

    /// Replaces the `.auto` shape of fades by a fixed one: `.auto` follows
    /// what the fade crosses, so moving a clip would change it. A fade that
    /// was there keeps the shape it had before the edit; one just added gets
    /// the shape in `fadeSettings`, or else the one that fits its place.
    private func fixFadeShapes(on changed: [AudioTrack], since snapshot: ClipEditSnapshot, added: Set<ClipEdge>, continuous: Set<ClipEdge>) {
        for track in changed {
            let spans = ClipLayering.spans(for: track.clips)
            for clip in track.clips {
                for atStart in [true, false] {
                    let duration = atStart ? clip.fadeInDuration : clip.fadeOutDuration
                    guard duration > 0, (atStart ? clip.fadeInCurve : clip.fadeOutCurve) == .auto else { continue }
                    let old = snapshot.clipsByTrack.values.lazy
                        .compactMap { clips in clips.first { $0.id == clip.id }.map { (clip: $0, lane: clips) } }.first
                    let oldDuration = old.map { atStart ? $0.clip.fadeInDuration : $0.clip.fadeOutDuration }
                    let oldCurve = old.map { atStart ? $0.clip.fadeInCurve : $0.clip.fadeOutCurve }
                    let edge = ClipEdge(clipID: clip.id, atStart: atStart)
                    let chosen = fadeSettings.curve(atStart: atStart)
                    let shape: FadeCurve
                    if let old, let oldDuration, oldDuration > 0, oldCurve == .auto {
                        shape = ClipLayering.resolvedCurve(old.lane.map(\.seamSource.span), clip: clip.id, atStart: atStart)
                    } else if added.contains(edge), chosen != .auto {
                        shape = chosen
                    } else if continuous.contains(edge) {
                        shape = .linear
                    } else {
                        shape = ClipLayering.resolvedCurve(spans, clip: clip.id, atStart: atStart)
                    }
                    if atStart { clip.fadeInCurve = shape } else { clip.fadeOutCurve = shape }
                }
            }
        }
    }

    private func recordClipEdit() {
        undoStack.append(makeClipEditSnapshot())
        redoStack.removeAll()
        updateHistoryAvailability()
    }

    func clearClipEditHistory() {
        cancelStripSilence()
        closeClipPitch()
        undoStack.removeAll()
        redoStack.removeAll()
        updateHistoryAvailability()
    }

    private func updateHistoryAvailability() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
    }

    private func restoreClipEditSnapshot(_ snapshot: ClipEditSnapshot) {
        closeClipPitch()
        if snapshot.restoresTempoMap {
            let old = tempoMap
            audioEngine.tempoMap = snapshot.tempoMap
            keepView(from: old, to: snapshot.tempoMap)
        }
        Self.restoreMissingStretchedFiles(snapshot.clipsByTrack.values.flatMap { $0.map { ($0.fileURL, $0.tempo) } })
        // A track added after the snapshot is left as it is (adding tracks
        // is not undone), rather than emptied.
        for track in tracks where snapshot.clipsByTrack[track.id] != nil {
            let restoredClips = (snapshot.clipsByTrack[track.id] ?? []).map { item in
                let clip = AudioClip(id: item.id, startTime: item.startTime, fileURL: item.fileURL)
                clip.loadMetadata()
                clip.setTrim(
                    startTime: item.startTime,
                    sourceStartTime: item.sourceStartTime,
                    duration: item.duration
                )
                clip.setGainDB(item.gainDB)
                clip.setFadeInDuration(item.fadeInDuration)
                clip.setFadeOutDuration(item.fadeOutDuration)
                clip.fadeInCurve = item.fadeInCurve
                clip.fadeOutCurve = item.fadeOutCurve
                clip.sourceTakeNumber = item.sourceTakeNumber
                clip.isMuted = item.isMuted
                clip.tempo = item.tempo
                return clip
            }
            track.replaceClips(restoredClips)
            track.volumeAutomation = snapshot.volumeAutomationByTrack[track.id] ?? []
            // Edits never reach a track hidden in a closed folder.
            track.selectedClipIDs = isTrackVisible(track) ? snapshot.selectedClipIDs[track.id] ?? [] : []
            defer { pianoRoll.validateSelection() }
            if let midiClips = snapshot.midiClipsByTrack[track.id] {
                track.replaceMIDIClips(midiClips.map { item in
                    MIDIClip(
                        id: item.id,
                        startTick: item.startTick,
                        lengthTicks: item.lengthTicks,
                        contentOffsetTicks: item.contentOffsetTicks,
                        isMuted: item.isMuted,
                        notes: item.notes,
                        events: item.events
                    )
                })
                track.selectedMIDIClipIDs = isTrackVisible(track) ? snapshot.selectedMIDIClipIDs[track.id] ?? [] : []
            }
        }
        audioEngine.masterAutomation.volumeAutomation = snapshot.masterVolumeAutomation
        audioEngine.updateMasterVolumeAutomation()
        // Adding or removing the chord track is not undone, only its chords.
        if let chordTrack, let chords = snapshot.chords {
            chordTrack.chords = chords
            chordTrack.selectedIDs.formIntersection(Set(chords.map(\.id)))
            chordTrack.editingID = nil
        }
        audioEngine.syncTracks(tracks, fxChannels: fxChannels)
    }

    public func undo() {
        // Nothing was done yet: undoing is not doing it.
        guard silencePreview == nil else {
            cancelStripSilence()
            return
        }
        // Not until the takes are finalized: the snapshot has no take yet.
        guard !audioEngine.isPlaying && !audioEngine.isRecordingLocked,
              let snapshot = undoStack.popLast() else { return }
        var current = makeClipEditSnapshot()
        current.restoresTempoMap = snapshot.restoresTempoMap
        redoStack.append(current)
        restoreClipEditSnapshot(snapshot)
        updateHistoryAvailability()
    }

    public func redo() {
        cancelStripSilence()
        guard !audioEngine.isPlaying && !audioEngine.isRecordingLocked,
              let snapshot = redoStack.popLast() else { return }
        var current = makeClipEditSnapshot()
        current.restoresTempoMap = snapshot.restoresTempoMap
        undoStack.append(current)
        restoreClipEditSnapshot(snapshot)
        updateHistoryAvailability()
    }

    private func setupPeakObserver() {
        MyDAWNotificationCenter.shared.addObserver(
            forName: .audioEngineUpdatedPeaks,
            object: nil,
            queue: nil
        ) { [weak self] notif in
            Task { @MainActor [weak self] in
                guard let self = self,
                      let userInfo = notif.userInfo,
                      let peaks = userInfo["peaks"] as? [Float] else { return }

                let liveChannelWaveforms = userInfo["liveChannelWaveforms"] as? [UUID: [[(min: Float, max: Float)]]] ?? [:]
                let outputPeaks = userInfo["outputPeaks"] as? [UUID: StereoPeak] ?? [:]
                let fxOutputPeaks = userInfo["fxOutputPeaks"] as? [UUID: StereoPeak] ?? [:]
                for channel in self.fxChannels {
                    // Publishes only what changed.
                    channel.meter.update(
                        inputPeak: 0,
                        outputPeak: channel.outputStereoPeak.falling(to: fxOutputPeaks[channel.id] ?? .zero, by: 0.82)
                    )
                }

                // Update track input peak meters
                for track in self.tracks {
                    let inputPeak: Float
                    if track.isAudioRecordArmed {
                        let ch0 = track.inputChannelIndex
                        let ch1 = ch0 + 1
                        var rawPeak: Float = 0.0
                        if ch0 < peaks.count {
                            rawPeak = peaks[ch0]
                        }
                        if track.channelMode == .stereo && ch1 < peaks.count {
                            rawPeak = max(rawPeak, peaks[ch1])
                        }
                        // Fast attack, smooth decay
                        inputPeak = max(rawPeak, track.currentInputPeak * 0.85)
                    } else {
                        inputPeak = max(0.0, track.currentInputPeak * 0.70)
                    }
                    track.meter.update(
                        inputPeak: inputPeak,
                        outputPeak: track.outputStereoPeak.falling(to: outputPeaks[track.id] ?? .zero, by: 0.82)
                    )

                    // Append live waveform points if recording
                    if let channelPoints = liveChannelWaveforms[track.id], !channelPoints.isEmpty {
                        track.recordingTarget.appendLiveChannelPeaks(channelPoints)
                    }
                }
            }
        }
    }

    public func addTrack(name: String? = nil, mode: ChannelMode = .stereo, isArmed: Bool = false) {
        insertNewTrack(name: name, mode: mode, isArmed: isArmed, at: newTrackPlace())
    }

    /// Adds a track at `place.index` in the rows, inside `place.folder`, and
    /// makes it the current track.
    @discardableResult
    func insertNewTrack(
        kind: TrackKind = .audio,
        name: String? = nil,
        mode: ChannelMode = .stereo,
        isArmed: Bool = false,
        instrument: TrackPluginDescriptor? = nil,
        at place: (index: Int, folder: TrackFolder?)
    ) -> AudioTrack {
        let index = tracks.filter { !$0.kind.isMixerOnly && $0.kind != .take }.count + 1
        let trackName = name ?? (kind == .instrument ? "Instrument \(index)" : "Audio \(index)")

        let newTrack = AudioTrack(
            kind: kind,
            name: trackName,
            channelMode: mode,
            inputChannelIndex: 0,
            isRecordArmed: isArmed,
            color: place.folder?.color ?? defaultColors[(index - 1) % defaultColors.count],
            instrument: instrument
        )
        newTrack.folderID = place.folder?.id
        if let folder = place.folder, !folder.isOpen {
            // The new track becomes the current one, so it is shown.
            folder.isOpen = true
        }
        rows.insert(.track(newTrack), at: place.index)
        applyFolderStates()
        selectedTrackId = newTrack.id
        audioEngine.syncTracks(tracks, fxChannels: fxChannels)
        matchToGroup(newTrack)
        return newTrack
    }

    // MARK: Instrument tracks

    /// Instruments are built and replaced only while stopped: a running
    /// engine may defer the connection (see the plan's known pitfalls).
    public var canChangeInstrument: Bool {
        !audioEngine.isPlaying && !audioEngine.isRecording
    }

    /// Adds an instrument track playing `instrument`, armed so the keyboard
    /// plays it right away, and opens the instrument's window. With
    /// `rowID`, the track goes above that row as `addTrack(above:)` does.
    public func addInstrumentTrack(_ instrument: TrackPluginDescriptor, above rowID: UUID? = nil) {
        guard canChangeInstrument else { return }
        var place = newTrackPlace()
        if let rowID, let index = rows.firstIndex(where: { $0.id == rowID }) {
            switch rows[index] {
            case .track(let track): place = (index, folder(withID: track.folderID))
            case .folder(let folder): place = (index + 1, folder)
            }
        }
        let plugin = instrument.newInstance()
        insertNewTrack(
            kind: .instrument,
            name: Self.trackName(forInstrument: plugin),
            isArmed: true,
            instrument: plugin,
            at: place
        )
        audioEngine.openPluginUI(pluginID: plugin.id)
    }

    /// Replaces the track's instrument (nil: none). A track still named
    /// after its old instrument (or never renamed) takes the new one's name.
    public func setInstrument(_ instrument: TrackPluginDescriptor?, for track: AudioTrack) {
        guard canChangeInstrument, track.kind == .instrument else { return }
        let oldName = track.instrument.map(Self.trackName(forInstrument:))
        let plugin = instrument?.newInstance()
        if let plugin, track.name == oldName || track.name.hasPrefix("Instrument ") {
            track.name = Self.trackName(forInstrument: plugin)
        }
        // The new instrument has outputs of its own.
        rows.removeAll { $0.track?.parentTrackID == track.id }
        if !tracks.contains(where: { $0.id == selectedTrackId }) { selectedTrackId = track.id }
        track.instrument = plugin
        audioEngine.syncTracks(tracks, fxChannels: fxChannels)
        if let plugin {
            audioEngine.openPluginUI(pluginID: plugin.id)
        }
    }

    public func openInstrumentUI(for track: AudioTrack) {
        guard let instrument = track.instrument else { return }
        audioEngine.openPluginUI(pluginID: instrument.id)
    }

    /// "Vendor: Bass" → "Bass", "Vendor: Piano 80 (0->2)" →
    /// "Piano 80".
    static func trackName(forInstrument instrument: TrackPluginDescriptor) -> String {
        var name = instrument.name
        if let colon = name.range(of: ": ") {
            name = String(name[colon.upperBound...])
        }
        if let channels = name.range(of: #"\s*\(\d+->\d+\)$"#, options: .regularExpression) {
            name.removeSubrange(channels)
        }
        return name.isEmpty ? instrument.name : name
    }

    // MARK: MIDI file import

    /// File > Import MIDI File…: into the current track when it is an
    /// instrument track.
    public func chooseMIDIFileToImport() {
        guard canChangeInstrument else { return }
        let panel = NSOpenPanel()
        panel.title = String(localized: "Import MIDI File")
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.midi]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importMIDIFile(url, intoTrackId: selectedTrackId)
    }

    /// Reads a Standard MIDI File into MIDI clips at the file's positions.
    /// The first of its tracks goes into the instrument track `trackId` (if
    /// it is one); the others get new instrument tracks, named after the
    /// file's tracks, for which an instrument is then chosen. Each clip runs
    /// from the bar of its first event to the end of the bar of its last.
    /// The clips are one undo step; the file's tempos and time signatures,
    /// when used, are the step before it.
    public func importMIDIFile(_ url: URL, intoTrackId trackId: UUID? = nil) {
        guard canChangeInstrument else { return }
        let file: StandardMIDIFile
        do {
            file = try StandardMIDIFile(contentsOf: url)
        } catch {
            presentProjectError(String(localized: "Could not read the MIDI file.\n\n\(error.localizedDescription)"))
            return
        }
        guard !file.tracks.isEmpty else {
            presentProjectError(String(localized: "The MIDI file has no notes."))
            return
        }
        let usesTempo = !file.tempos.isEmpty && !Self.areSameTempos(file.tempos, tempoMap.tempos)
            && confirmAdoptMIDIFileTempo(file.tempos)
        // Time signatures MyDAW cannot select stay out, without asking.
        let fileMeters = file.selectableMeters
        let usesMeter = !fileMeters.isEmpty && fileMeters != tempoMap.meters && confirmAdoptMIDIFileMeter(fileMeters)
        let takenBack = takenBackEditCount
        adopt(tempos: usesTempo ? file.tempos : nil, meters: usesMeter ? fileMeters : nil)
        // Cancelled while recordings were fitted to the tempo, or failed: not
        // the notes alone, at another tempo than asked for.
        guard takenBackEditCount == takenBack else { return }
        let map = tempoMap
        var target = tracks.first { $0.id == trackId && $0.kind == .instrument }
        var imported: [(track: AudioTrack, clip: MIDIClip)] = []
        for fileTrack in file.tracks {
            guard let first = fileTrack.firstTick, let last = fileTrack.lastTick else { continue }
            let firstBar = map.bar(atTick: first)
            let clipStart = firstBar.startTick
            let clipEnd = max(firstBar.endTick, map.barEnd(atTick: last))
            let clip = MIDIClip(
                startTick: clipStart,
                lengthTicks: clipEnd - clipStart,
                notes: fileTrack.notes.map { note in
                    var note = note
                    note.startTick -= clipStart
                    return note
                },
                events: fileTrack.events.map { event in
                    var event = event
                    event.tick -= clipStart
                    return event
                }
            )
            let track: AudioTrack
            if let existing = target {
                track = existing
                target = nil
            } else {
                track = insertNewTrack(
                    kind: .instrument,
                    name: fileTrack.name ?? url.deletingPathExtension().lastPathComponent,
                    at: newTrackPlace()
                )
            }
            imported.append((track, clip))
        }
        // One undo step, with the new tracks already there: adding tracks is
        // not undone, so undo leaves them empty.
        beginClipEdit()
        for (track, clip) in imported { track.restoreMIDIClip(clip) }
        endClipEdit()
        selectedTrackId = imported.first?.track.id ?? selectedTrackId
        audioEngine.syncTracks(tracks, fxChannels: fxChannels)
    }

    // MARK: MIDI file export

    /// File > Export MIDI Files: one Standard MIDI File for each instrument
    /// track with something to play, like stems, in the `midi` folder of the
    /// project folder. Every file starts at the song's start. Muted clips
    /// and notes are left out; the tracks' M and S do not matter.
    public func exportMIDIFiles() {
        guard canChangeInstrument, let projectFolderURL else { return }
        let folderURL = projectFolderURL.appendingPathComponent("midi", isDirectory: true)
        var files: [(url: URL, data: Data)] = []
        // Numbered from the top as in the track list; takes do not count.
        for (index, track) in ControlReferences.arrangerTracks(self).enumerated() where track.kind == .instrument {
            var output = StandardMIDIFile.OutputTrack(name: track.name)
            for clip in track.midiClips where !clip.isMuted {
                output.add(clip, origin: 0)
            }
            guard !output.messages.isEmpty else { continue }
            let name = Self.midiFileName(number: index + 1, folder: folder(withID: track.folderID)?.name, track: track.name)
            files.append((
                folderURL.appendingPathComponent(name),
                StandardMIDIFile.data(output, format: 1, tempoMap: tempoMap)
            ))
        }
        guard !files.isEmpty else {
            presentProjectError(String(localized: "There are no MIDI notes to export."))
            return
        }
        let existing = files.filter { FileManager.default.fileExists(atPath: $0.url.path) }.count
        if existing > 0, !confirmReplaceMIDIFiles(existing) { return }
        do {
            try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
            for file in files {
                try file.data.write(to: file.url, options: .atomic)
            }
        } catch {
            presentProjectError(String(localized: "Could not write the MIDI files.\n\n\(error.localizedDescription)"))
            return
        }
        let alert = NSAlert()
        alert.messageText = String(localized: "MIDI files exported.")
        alert.informativeText = String(localized: "Files: \(files.count)\nFolder: \(folderURL.path)")
        alert.addButton(withTitle: String(localized: "OK"))
        alert.addButton(withTitle: String(localized: "Show in Finder"))
        if alert.runModal() == .alertSecondButtonReturn {
            NSWorkspace.shared.activateFileViewerSelecting(files.map(\.url))
        }
    }

    /// "3_Drums_Kick.mid": the track's number, its folder's name (NoFolder
    /// outside any folder) and its own name.
    static func midiFileName(number: Int, folder: String?, track: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters).union(.newlines)
        var name = "\(number)_\(folder ?? "NoFolder")_\(track)"
            .components(separatedBy: forbidden).joined(separator: "-")
        // A file name holds 255 bytes, ".mid" (and a temporary suffix while
        // it is written) included.
        while name.utf8.count > 200 { name.removeLast() }
        return name + ".mid"
    }

    private func confirmReplaceMIDIFiles(_ count: Int) -> Bool {
        let alert = NSAlert()
        alert.messageText = String(localized: "Replace the exported MIDI files?")
        alert.informativeText = String(localized: "Files with the same names in the midi folder: \(count)")
        alert.addButton(withTitle: String(localized: "Replace"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func confirmAdoptMIDIFileTempo(_ tempos: [TempoPoint]) -> Bool {
        let alert = NSAlert()
        alert.messageText = String(localized: "Use the MIDI file's tempo?")
        let tempo = Self.tempoText(tempos[0].bpm)
        alert.informativeText = tempos.count == 1 && tempoMap.hasOneTempo
            ? String(localized: "The file is at \(tempo) BPM; the project is at \(Self.tempoText(tempoMap.startBPM)) BPM.")
            : String(localized: "Tempos in the file: \(tempos.count), starting at \(tempo) BPM. They replace all tempos of the project.")
        alert.addButton(withTitle: String(localized: "Use File Tempo"))
        alert.addButton(withTitle: String(localized: "Keep Project Tempo"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func confirmAdoptMIDIFileMeter(_ meters: [MeterChange]) -> Bool {
        let alert = NSAlert()
        alert.messageText = String(localized: "Use the MIDI file's time signature?")
        let meter = meters[0].meter.text
        alert.informativeText = meters.count == 1 && tempoMap.meters.count == 1
            ? String(localized: "The file is in \(meter); the project is in \(tempoMap.startMeter.text).")
            : String(localized: "Time signatures in the file: \(meters.count), starting with \(meter). They replace all time signatures of the project.")
        alert.addButton(withTitle: String(localized: "Use File Time Signature"))
        alert.addButton(withTitle: String(localized: "Keep Project Time Signature"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    public func importAudioFile(_ url: URL, intoTrackId trackId: UUID) {
        guard !audioEngine.isPlaying && !audioEngine.isRecording,
              let track = tracks.first(where: { $0.id == trackId }),
              track.kind.holdsAudioClips else { return }

        do {
            // Files at another sample rate or bit depth are converted to a
            // 24-bit WAV at the current rate as they are copied in.
            let targetSampleRate = audioEngine.hardwareSampleRate
            let managedURL = try ClipAudioProcessing.is24BitPCM(url, sampleRate: targetSampleRate)
                ? managedRecordingURL(for: url)
                : convertedRecordingURL(for: url, sampleRate: targetSampleRate)
            // One undo step, so undo takes the imported clip away again.
            recordClipEdit()
            let clip = track.addClip(startTime: audioEngine.currentTime, fileURL: managedURL)
            clip.loadMetadata()
            selectClip(trackId: trackId, clipId: clip.id)
            audioEngine.syncTracks(tracks, fxChannels: fxChannels)
        } catch {
            presentProjectError(String(localized: "Could not read the WAV file.\n\n\(error.localizedDescription)"))
        }
    }

    public func locateClipFile(trackId: UUID, clipId: UUID) {
        guard !audioEngine.isPlaying && !audioEngine.isRecording,
              let track = tracks.first(where: { $0.id == trackId }),
              let clip = track.clips.first(where: { $0.id == clipId }) else { return }

        let panel = NSOpenPanel()
        panel.title = String(localized: "Choose Recording File")
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.wav]
        guard panel.runModal() == .OK, let sourceURL = panel.url else { return }

        do {
            let file = try AVAudioFile(forReading: sourceURL)
            let sampleRate = file.fileFormat.sampleRate
            let expectedSampleRate = audioEngine.hardwareSampleRate
            guard abs(sampleRate - expectedSampleRate) <= 0.5 else {
                presentProjectError(String(localized: "This recording file cannot be used.\n\nSample rate: \(Int(sampleRate)) Hz (required: \(Int(expectedSampleRate)) Hz)"))
                return
            }

            let managedURL = try managedRecordingURL(for: sourceURL)
            let originalFileName = clip.fileURL.lastPathComponent
            for candidateTrack in tracks {
                for candidateClip in candidateTrack.clips
                    where candidateClip.fileURL.lastPathComponent == originalFileName {
                    candidateClip.replaceFile(with: managedURL)
                }
            }
            audioEngine.syncTracks(tracks, fxChannels: fxChannels)
        } catch {
            presentProjectError(String(localized: "Could not read the recording file.\n\n\(error.localizedDescription)"))
        }
    }

    public enum MasterExportStage {
        /// `loadingInstruments`: only while one of MyDAW's own instruments is
        /// still reading its sounds.
        case loadingInstruments, capturing, converting, cancelling
    }

    public func beginMasterExportDialog() {
        guard !audioEngine.isPlaying && !audioEngine.isRecording else { return }
        let savedName = masterExportFileName ?? defaultMasterExportBaseName
        let savedExtension = (savedName as NSString).pathExtension.lowercased()
        masterExportBaseName = ExportSettings.FileFormat(rawValue: savedExtension) != nil
            ? (savedName as NSString).deletingPathExtension
            : savedName
        if !hasSavedMasterExportSettings,
           ExportSettings.sampleRates.contains(audioEngine.hardwareSampleRate) {
            // First export of this project: the rate it is recorded at.
            masterExportSettings.sampleRate = audioEngine.hardwareSampleRate
        }
        masterExportSettings.normalize()
        if let folder = masterExportFolderURL,
           !FileManager.default.fileExists(atPath: folder.path) {
            masterExportFolderURL = nil
        }
        masterExportCompleted = false
        masterExportError = nil
        masterExportProgress = 0.0
        isShowingMasterExportDialog = true
    }

    /// The folder the export goes to.
    public var masterExportFolder: URL {
        masterExportFolderURL ?? projectFolderURL ?? audioEngine.recordingsDirectory.deletingLastPathComponent()
    }

    public func chooseMasterExportFolder() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Choose Export Folder")
        panel.prompt = String(localized: "Choose")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = masterExportFolder
        guard panel.runModal() == .OK, let url = panel.url else { return }
        masterExportFolderURL = url.standardizedFileURL
        masterExportCompleted = false
        masterExportError = nil
    }

    /// "<project name>_Master_Mix".
    private var defaultMasterExportBaseName: String {
        let projectName = currentProjectURL?.deletingPathExtension().lastPathComponent
            ?? projectFolderURL?.lastPathComponent
            ?? "MyDAW"
        return "\(projectName)_Master_Mix"
    }

    /// Captures the master mix, the view following the playhead as in
    /// playback. Afterwards the view is back where it was, as the playhead is.
    func captureMasterMix(
        to url: URL, startTime: Double, endTime: Double, inRealTime: Bool,
        onStage: (MasterExportStage) -> Void, progress: @escaping (Double) -> Void
    ) async throws {
        // A note held in the plug-in's window is not part of the mix.
        ARAClipEditor.shared.close()
        try await audioEngine.waitForPluginStates(of: tracks, fxChannels: fxChannels)
        let ownInstrumentTracks = audioEngine.tracksWithOwnInstruments(tracks)
        if !ownInstrumentTracks.isEmpty {
            try await audioEngine.waitForInstrumentSounds(of: ownInstrumentTracks) { onStage(.loadingInstruments) }
            onStage(.capturing)
        }
        let scrollTime = timelineScrollTime
        revealPlayhead(at: startTime)
        var isInterrupted = false
        defer {
            if autoScrollEnabled, !isInterrupted, timelineScrollTime != scrollTime {
                timelineScrollTime = scrollTime
            }
        }
        do {
            try await audioEngine.exportMasterMix(
                to: url, startTime: startTime, endTime: endTime,
                tracks: tracks, fxChannels: fxChannels, inRealTime: inRealTime, progress: progress
            )
        } catch let error as MasterExportInterrupted {
            isInterrupted = true
            throw error
        }
    }

    /// With auto-scroll on, scrolls to `time` when it is off screen: playing
    /// on only scrolls forward, so a start left of the view stayed unseen.
    func revealPlayhead(at time: Double) {
        guard autoScrollEnabled else { return }
        let visible = Double(max(1.0, timelineViewportWidth) / max(0.001, pixelsPerSecond))
        guard time < timelineScrollTime || time >= timelineScrollTime + visible * 0.9 else { return }
        timelineScrollTime = max(0.0, time - visible * 0.1)
    }

    public func exportMasterMix(startTime: Double, endTime: Double) {
        guard !isExportingMasterMix else { return }
        var settings = masterExportSettings
        settings.normalize()
        masterExportSettings = settings

        var name = masterExportBaseName.trimmingCharacters(in: .whitespacesAndNewlines)
        let typedExtension = (name as NSString).pathExtension.lowercased()
        if ExportSettings.FileFormat(rawValue: typedExtension) != nil {
            name = (name as NSString).deletingPathExtension
        }
        guard !name.isEmpty, !name.hasPrefix("."),
              name.rangeOfCharacter(from: CharacterSet(charactersIn: "/:")) == nil else {
            masterExportError = String(localized: "The name cannot be empty, start with “.”, or contain “/” or “:”.")
            return
        }
        masterExportBaseName = name
        let fileName = "\(name).\(settings.format.fileExtension)"
        let url = masterExportFolder.appendingPathComponent(fileName)

        if FileManager.default.fileExists(atPath: url.path) {
            let replace = NSAlert()
            replace.messageText = String(localized: "\(fileName) already exists. Do you want to replace it?")
            replace.alertStyle = .warning
            replace.addButton(withTitle: String(localized: "Replace"))
            let keepButton = replace.addButton(withTitle: String(localized: "Cancel"))
            keepButton.keyEquivalent = "\u{1b}"
            guard replace.runModal() == .alertFirstButtonReturn else { return }
        }

        masterExportFileName = fileName
        hasSavedMasterExportSettings = true
        isExportingMasterMix = true
        masterExportCompleted = false
        masterExportError = nil
        masterExportStage = .capturing
        masterExportProgress = 0.0

        // The master is captured into a float file, then
        // converted to the chosen format.
        let captureURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("MyDAW-export-\(UUID().uuidString).caf")
        masterExportTask = Task { @MainActor in
            var isWritingOutput = false
            defer {
                try? FileManager.default.removeItem(at: captureURL)
                masterExportTask = nil
                if Task.isCancelled { isShowingMasterExportDialog = false }
            }
            do {
                try await captureMasterMix(
                    to: captureURL,
                    startTime: startTime,
                    endTime: endTime,
                    inRealTime: settings.rendersInRealTime,
                    onStage: { masterExportStage = $0 },
                    progress: { fraction in
                        self.masterExportProgress = fraction
                    }
                )
                try Task.checkCancellation()
                masterExportStage = .converting
                masterExportProgress = 0.0
                isWritingOutput = true
                let conversion = Task.detached(priority: .userInitiated) {
                    try ExportEncoder.encode(source: captureURL, to: url, settings: settings) { fraction in
                        Task { @MainActor in
                            guard self.masterExportStage == .converting else { return }
                            self.masterExportProgress = fraction
                        }
                    }
                }
                try await withTaskCancellationHandler {
                    try await conversion.value
                } onCancel: {
                    conversion.cancel()
                }
                isExportingMasterMix = false
                masterExportCompleted = true
            } catch {
                isExportingMasterMix = false
                // A partly written file is not kept.
                if isWritingOutput {
                    try? FileManager.default.removeItem(at: url)
                }
                if !Task.isCancelled && !(error is CancellationError) {
                    masterExportError = error.localizedDescription
                }
            }
        }
    }

    /// The dialog closes when the export has ended, at once as a rule: until
    /// then the engine is not free, and the dialog keeps the window from it.
    public func cancelMasterExport() {
        guard isExportingMasterMix else { return }
        masterExportStage = .cancelling
        masterExportTask?.cancel()
    }

    /// A plug-in keeps an export waiting: a fader moved now would wait for it
    /// too, perhaps for ever. An export from the dialog has that in front of
    /// the window; for one started from outside, clicks and keys there are
    /// dropped, and a sheet follows when it takes longer. Plug-in windows stay
    /// usable: the plug-in may wait for an answer in its own.
    private func offlineRenderStalled(for seconds: TimeInterval) {
        guard seconds > 0 else {
            renderStallEventMonitor.map(NSEvent.removeMonitor)
            renderStallEventMonitor = nil
            if let sheet = renderStallAlert?.window { sheet.sheetParent?.endSheet(sheet, returnCode: .abort) }
            renderStallAlert = nil
            return
        }
        guard !isShowingMasterExportDialog, let window = UpdateChecker.mainWindow else { return }
        if renderStallEventMonitor == nil {
            renderStallEventMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.keyDown, .leftMouseDown, .leftMouseDragged, .rightMouseDown, .otherMouseDown, .scrollWheel]
            ) { [weak window] in $0.window === window ? nil : $0 }
        }
        guard seconds > 5, renderStallAlert == nil, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "The export is waiting for a plug-in.")
        alert.informativeText = String(localized: "When the plug-in responds, the export goes on and this message closes by itself.")
        alert.addButton(withTitle: String(localized: "Cancel Export"))
        renderStallAlert = alert
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { ExportCommands.cancelJob() }
        }
    }

    /// Until the render of an export has ended, a control that reaches the
    /// engine could freeze MyDAW for good: clicks and keys are dropped, for a
    /// moment as a rule. When a plug-in hangs in there, which only ends with
    /// the process, an alert takes over that offers to restart.
    private func offlineRenderEnd(_ end: AudioEngineManager.OfflineRenderEnd) {
        renderEndEventMonitor.map(NSEvent.removeMonitor)
        renderEndEventMonitor = nil
        switch end {
        case .awaited:
            renderEndEventMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
            ) { NSApp.modalWindow == nil || NSApp.modalWindow?.isSheet == true ? nil : $0 }
        case .overdue:
            askAboutHungExport(after: 0)
        case .reached:
            closeHungExportAlert()
        }
    }

    private func askAboutHungExport(after delay: Double) {
        // From a timer, not a task: those could not run under the alert.
        let timer = Timer(timeInterval: max(0.01, delay), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.showHungExportAlert() }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private func showHungExportAlert() {
        guard audioEngine.isRenderHung, !isRelaunching else { return }
        // Another question is open, such as the one on quitting.
        guard NSApp.modalWindow == nil || NSApp.modalWindow?.isSheet == true else { return askAboutHungExport(after: 1) }
        let alert = NSAlert()
        alert.messageText = String(localized: "A plug-in does not respond, so the export cannot be ended.")
        alert.informativeText = String(localized: "MyDAW needs to restart. You can save the project first; the plug-in settings are saved as they were when the export started. If the plug-in responds again, this message closes by itself.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "Save and Restart"))
        alert.addButton(withTitle: String(localized: "Restart Without Saving"))
        hungExportAlert = alert
        defer { hungExportAlert = nil }
        while audioEngine.isRenderHung {
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                // A failed save has said why, and asks again.
                guard saveProject() else { continue }
            case .alertSecondButtonReturn:
                break
            default:
                return
            }
            return relaunch(projectURL: currentProjectURL, sampleRate: audioEngine.deviceSampleRate)
        }
    }

    private func closeHungExportAlert() {
        guard let alert = hungExportAlert, NSApp.modalWindow === alert.window else { return }
        NSApp.stopModal(withCode: .abort)
        // The modal loop looks at that only after an event.
        if let event = NSEvent.otherEvent(
            with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0
        ) {
            NSApp.postEvent(event, atStart: true)
        }
    }

    func managedRecordingURL(for sourceURL: URL) throws -> URL {
        let recordingsURL = audioEngine.recordingsDirectory.standardizedFileURL
        let sourceStandardizedURL = sourceURL.standardizedFileURL
        let recordingsPath = recordingsURL.path.hasSuffix("/")
            ? recordingsURL.path
            : recordingsURL.path + "/"

        if sourceStandardizedURL.path.hasPrefix(recordingsPath) {
            return sourceStandardizedURL
        }

        try FileManager.default.createDirectory(
            at: recordingsURL,
            withIntermediateDirectories: true
        )

        let destinationURL = importDestinationURL(for: sourceURL, in: recordingsURL)
        try FileManager.default.copyItem(at: sourceStandardizedURL, to: destinationURL)
        return destinationURL
    }

    /// Writes a 24-bit WAV copy of `sourceURL` at `sampleRate` into the
    /// recordings folder and returns its URL.
    func convertedRecordingURL(for sourceURL: URL, sampleRate: Double) throws -> URL {
        let recordingsURL = audioEngine.recordingsDirectory.standardizedFileURL
        try FileManager.default.createDirectory(at: recordingsURL, withIntermediateDirectories: true)
        let destinationURL = importDestinationURL(for: sourceURL, in: recordingsURL)
        do {
            try ClipAudioProcessing.writeConverted(from: sourceURL, to: destinationURL, sampleRate: sampleRate)
        } catch {
            try? FileManager.default.removeItem(at: destinationURL)
            throw error
        }
        return destinationURL
    }

    /// "Import_001.wav", "Import_002.wav", …
    private func importDestinationURL(for sourceURL: URL, in recordingsURL: URL) -> URL {
        RecordingFileName.nextURL(in: recordingsURL, stem: "Import")
    }

    public func insertPlugin(_ descriptor: TrackPluginDescriptor, into trackID: UUID) {
        guard !audioEngine.isPlaying && !audioEngine.isRecording else { return }
        guard let track = tracks.first(where: { $0.id == trackID }) else { return }
        track.insertPlugin(descriptor.newInstance())
        audioEngine.syncTracks(tracks, fxChannels: fxChannels)
    }

    public func removePlugin(_ pluginID: UUID, from trackID: UUID) {
        guard !audioEngine.isPlaying && !audioEngine.isRecording else { return }
        guard let track = tracks.first(where: { $0.id == trackID }) else { return }
        track.removePlugin(id: pluginID)
        audioEngine.syncTracks(tracks, fxChannels: fxChannels)
    }

    public func togglePlugin(_ pluginID: UUID, on trackID: UUID) {
        guard let track = tracks.first(where: { $0.id == trackID }),
              let index = track.plugins.firstIndex(where: { $0.id == pluginID }) else { return }
        track.plugins[index].enabled.toggle()
        audioEngine.setPluginEnabled(pluginID, enabled: track.plugins[index].enabled)
    }

    public func addFXChannel() {
        // One past the highest default-named channel, so a name freed by a
        // removal is not given out again next to a channel that kept it.
        // Capped so a renamed "FX 9223372036854775807" cannot overflow.
        let number = min(fxChannels.compactMap { channel -> Int? in
            guard channel.name.hasPrefix("FX ") else { return nil }
            return Int(channel.name.dropFirst(3))
        }.max() ?? 0, 999_999) + 1
        let channel = FXChannel(name: "FX \(number)")
        // The FX channels share one colour, set from the line before them in
        // the mixer.
        if let color = fxChannels.first?.color {
            channel.color = color
        }
        fxChannels.append(channel)
        audioEngine.syncTracks(tracks, fxChannels: fxChannels)
    }

    public func renameFXChannel(id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let channel = fxChannels.first(where: { $0.id == id }) else { return }
        channel.name = trimmed
        // Send rows in track strips show FX names but observe only the project.
        objectWillChange.send()
    }

    public func removeFXChannel(id: UUID) {
        fxChannels.removeAll { $0.id == id }
        for track in tracks {
            track.fxSends.removeAll { $0.fxChannelID == id }
        }
        audioEngine.syncTracks(tracks, fxChannels: fxChannels)
    }

    public func setSend(trackID: UUID, fxChannelID: UUID, level: Float) {
        guard let track = tracks.first(where: { $0.id == trackID }) else { return }
        if let index = track.fxSends.firstIndex(where: { $0.fxChannelID == fxChannelID }) {
            track.fxSends[index].level = level
            track.fxSends[index].enabled = level > 0
        } else if level > 0 {
            track.fxSends.append(FXSend(fxChannelID: fxChannelID, level: level))
        }
        // Sends are always wired, so a level change is only a volume.
        if audioEngine.updateSendLevel(track: track, fxChannelID: fxChannelID) {
            // Whether a send is on decides which tracks an FX solo keeps.
            if tracks.contains(where: \.effectiveSoloed) || fxChannels.contains(where: \.isSoloed) {
                audioEngine.updateMixerLevels(tracks: tracks, fxChannels: fxChannels)
            }
        } else {
            audioEngine.syncTracks(tracks, fxChannels: fxChannels)
        }
    }

    public func insertPlugin(_ descriptor: TrackPluginDescriptor, intoFX fxChannelID: UUID) {
        guard !audioEngine.isPlaying && !audioEngine.isRecording else { return }
        guard let channel = fxChannels.first(where: { $0.id == fxChannelID }) else { return }
        channel.insertPlugin(descriptor.newInstance())
        audioEngine.syncTracks(tracks, fxChannels: fxChannels)
    }

    public func removePlugin(_ pluginID: UUID, fromFX fxChannelID: UUID) {
        guard !audioEngine.isPlaying && !audioEngine.isRecording else { return }
        guard let channel = fxChannels.first(where: { $0.id == fxChannelID }) else { return }
        channel.removePlugin(id: pluginID)
        audioEngine.syncTracks(tracks, fxChannels: fxChannels)
    }

    public func togglePlugin(_ pluginID: UUID, onFX fxChannelID: UUID) {
        guard let channel = fxChannels.first(where: { $0.id == fxChannelID }),
              let index = channel.plugins.firstIndex(where: { $0.id == pluginID }) else { return }
        channel.plugins[index].enabled.toggle()
        audioEngine.setPluginEnabled(pluginID, enabled: channel.plugins[index].enabled)
    }

    public func insertMasterPlugin(_ descriptor: TrackPluginDescriptor) {
        guard !audioEngine.isPlaying && !audioEngine.isRecording else { return }
        masterPlugins.append(descriptor.newInstance())
        audioEngine.syncTracks(tracks, fxChannels: fxChannels, masterPlugins: masterPlugins)
    }

    public func removeMasterPlugin(_ pluginID: UUID) {
        guard !audioEngine.isPlaying && !audioEngine.isRecording else { return }
        masterPlugins.removeAll { $0.id == pluginID }
        audioEngine.syncTracks(tracks, fxChannels: fxChannels, masterPlugins: masterPlugins)
    }

    public func toggleMasterPlugin(_ pluginID: UUID) {
        guard let index = masterPlugins.firstIndex(where: { $0.id == pluginID }) else { return }
        masterPlugins[index].enabled.toggle()
        audioEngine.setPluginEnabled(pluginID, enabled: masterPlugins[index].enabled)
    }

    public func openPluginUI(_ pluginID: UUID, on trackID: UUID) {
        guard tracks.first(where: { $0.id == trackID })?.plugins.contains(where: { $0.id == pluginID }) == true else {
            return
        }
        audioEngine.openPluginUI(pluginID: pluginID)
    }

    /// A plug-in dropped on a chain's insert list, before `targetPluginID`
    /// (at the end when nil). Within its own chain it moves; on another
    /// chain a copy with the same settings goes in and the original stays.
    public func dropPlugin(_ pluginID: UUID, before targetPluginID: UUID?, on chain: PluginChain) {
        guard !audioEngine.isPlaying && !audioEngine.isRecording,
              let sourceChain = pluginChain(containing: pluginID),
              var plugins = plugins(on: chain) else { return }
        if sourceChain == chain {
            guard pluginID != targetPluginID,
                  let sourceIndex = plugins.firstIndex(where: { $0.id == pluginID }) else { return }
            let plugin = plugins.remove(at: sourceIndex)
            let index = targetPluginID.flatMap { id in plugins.firstIndex(where: { $0.id == id }) } ?? plugins.endIndex
            plugins.insert(plugin, at: index)
        } else {
            guard let source = self.plugins(on: sourceChain)?.first(where: { $0.id == pluginID }) else { return }
            let copy = source.newInstance()
            // The copy picks up the state when its instance is built below.
            audioEngine.copyPluginStates([pluginID: copy.id])
            let index = targetPluginID.flatMap { id in plugins.firstIndex(where: { $0.id == id }) } ?? plugins.endIndex
            plugins.insert(copy, at: index)
        }
        setPlugins(plugins, on: chain)
        audioEngine.syncTracks(tracks, fxChannels: fxChannels, masterPlugins: masterPlugins)
    }

    private func pluginChain(containing pluginID: UUID) -> PluginChain? {
        if let track = tracks.first(where: { $0.plugins.contains(where: { $0.id == pluginID }) }) {
            return .track(track.id)
        }
        if let channel = fxChannels.first(where: { $0.plugins.contains(where: { $0.id == pluginID }) }) {
            return .fx(channel.id)
        }
        return masterPlugins.contains(where: { $0.id == pluginID }) ? .master : nil
    }

    private func plugins(on chain: PluginChain) -> [TrackPluginDescriptor]? {
        switch chain {
        case .track(let id): return tracks.first(where: { $0.id == id })?.plugins
        case .fx(let id): return fxChannels.first(where: { $0.id == id })?.plugins
        case .master: return masterPlugins
        }
    }

    private func setPlugins(_ plugins: [TrackPluginDescriptor], on chain: PluginChain) {
        switch chain {
        case .track(let id): tracks.first(where: { $0.id == id })?.plugins = plugins
        case .fx(let id): fxChannels.first(where: { $0.id == id })?.plugins = plugins
        case .master: masterPlugins = plugins
        }
    }

    public func deleteTrack(id: UUID) {
        // Not a track being recorded: its take is still being written.
        guard !(audioEngine.isRecordingLocked && tracks.first(where: { $0.id == id })?.isRecordArmed == true) else { return }
        // Its takes go with it (see `rowsWithChildTracksInPlace`).
        rows.removeAll { $0.id == id }
        if !tracks.contains(where: { $0.id == selectedTrackId }) {
            selectedTrackId = tracks.first?.id
        }
        audioEngine.syncTracks(tracks, fxChannels: fxChannels)
    }

    /// Asks before deleting, since removing a track cannot be undone.
    public func confirmDeleteTrack(id: UUID) {
        guard let track = tracks.first(where: { $0.id == id }),
              !(audioEngine.isRecordingLocked && track.isRecordArmed),
              confirmDeletion(
                  name: track.name,
                  detail: track.hasTakes
                      ? String(localized: "The track's takes, clips, plug-ins and sends will be removed. This cannot be undone.")
                      : String(localized: "The track's clips, plug-ins and sends will be removed. This cannot be undone.")
              ) else { return }
        deleteTrack(id: id)
    }

    /// Asks before removing, since removing an FX channel cannot be undone.
    public func confirmRemoveFXChannel(id: UUID) {
        guard let channel = fxChannels.first(where: { $0.id == id }),
              confirmDeletion(
                  name: channel.name,
                  detail: String(localized: "The FX channel's plug-ins and every track's send to it will be removed. This cannot be undone.")
              ) else { return }
        removeFXChannel(id: id)
    }

    /// Return and Escape both cancel, so a stray key press never deletes.
    func confirmDeletion(name: String, detail: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = String(localized: "Delete “\(name)”?")
        alert.informativeText = detail
        alert.alertStyle = .warning
        let deleteButton = alert.addButton(withTitle: String(localized: "Delete"))
        deleteButton.hasDestructiveAction = true
        deleteButton.keyEquivalent = ""
        let cancelButton = alert.addButton(withTitle: String(localized: "Cancel"))
        cancelButton.keyEquivalent = "\r"
        return alert.runModal() == .alertFirstButtonReturn
    }

    public func toggleRecordArm(for track: AudioTrack) {
        // What is recorded is fixed for the whole take (also the R key).
        guard !audioEngine.isRecordingLocked else { return }
        // A track in take mode records into its takes only.
        guard !track.hasTakes, track.kind != .take else { return }
        let isArmed = !track.isRecordArmed
        groupLanes(of: track).forEach { $0.isRecordArmed = isArmed }
        audioEngine.syncTracks(tracks, fxChannels: fxChannels)
    }

    /// The input a track is set to, whether the device has it or not.
    func inputName(for track: AudioTrack) -> String {
        let first = track.inputChannelIndex + 1
        return track.channelMode == .stereo
            ? String(localized: "Input \(first)-\(first + 1)")
            : String(localized: "Input \(first)")
    }

    /// Changing a track's channel mode leaves its files untouched: a mono
    /// track downmixes stereo clips as it plays, and a stereo track plays mono
    /// clips on both sides. Not on an armed track while recording, since the
    /// mode also sets how many input channels the recording captures.
    public func setInputRouting(for track: AudioTrack, channelMode: ChannelMode? = nil, inputChannelIndex: Int? = nil) {
        if let channelMode, !(audioEngine.isRecordingLocked && track.isRecordArmed) {
            track.channelMode = channelMode
            // Stereo pairs start on even channels (1-2, 3-4, …); an odd mono
            // input would otherwise pair with the next channel, which may not
            // exist. Mono keeps the pair's first channel.
            if channelMode == .stereo {
                let pairStart = track.inputChannelIndex - track.inputChannelIndex % 2
                let options = deviceManager.channels(for: .stereo)
                track.inputChannelIndex = options.contains { $0.channelOffset == pairStart }
                    ? pairStart
                    : (options.first?.channelOffset ?? 0)
            }
        }
        if let inputChannelIndex, !(audioEngine.isRecordingLocked && track.isRecordArmed) {
            track.inputChannelIndex = inputChannelIndex
        }
        audioEngine.syncTracks(tracks, fxChannels: fxChannels)
    }

    public func toggleInputMonitoring(for track: AudioTrack) {
        let isMonitoring = !track.isInputMonitoring
        groupLanes(of: track).forEach { $0.isInputMonitoring = isMonitoring }
        audioEngine.syncTracks(tracks, fxChannels: fxChannels)
    }

    public func toggleMute(for track: AudioTrack) {
        // Held on by its folder's M, which is turned off there.
        guard !track.isMutedByFolder else { return }
        track.isMuted.toggle()
        updateMixerLevelsAfterTrackControlChange()
    }

    public func toggleSolo(for track: AudioTrack) {
        guard !track.isSoloedByFolder else { return }
        track.isSoloed.toggle()
        updateMixerLevelsAfterTrackControlChange()
    }

    public func toggleMute(for channel: FXChannel) {
        channel.isMuted.toggle()
        updateMixerLevelsAfterTrackControlChange()
    }

    public func toggleSolo(for channel: FXChannel) {
        channel.isSoloed.toggle()
        updateMixerLevelsAfterTrackControlChange()
    }

    func updateMixerLevelsAfterTrackControlChange() {
        if audioEngine.isPlaying || audioEngine.isRecording {
            audioEngine.updateMixerLevels(tracks: tracks, fxChannels: fxChannels)
        } else {
            audioEngine.syncTracks(tracks, fxChannels: fxChannels)
        }
    }

    public func selectClip(trackId: UUID, clipId: UUID) {
        // In a group folder, the clips that go with it too.
        let selected = tracks.first { $0.id == trackId }.map { groupClipIDs(of: clipId, on: $0) } ?? [:]
        for track in tracks {
            track.selectedClipIDs = selected[track.id].map { [$0] } ?? []
            track.selectedMIDIClipIDs = []
        }
        timeSelection = nil
        clearAutomationSelection()
        selectedTrackId = trackId
    }

    /// Starts the drag preview for the clips of the current group drag.
    public func beginClipDragPreview() {
        clipDragPreview = ClipDragPreview(
            clipIDs: Set(groupDragStarts.keys),
            verticalOffset: 0,
            trackDelta: 0
        )
    }

    public func updateClipDragPreview(verticalOffset: CGFloat, trackDelta: Int) {
        guard var preview = clipDragPreview else { return }
        // Clips in a group folder are not lifted out of their lanes.
        preview.verticalOffset = isSelectionFixedToLanes ? 0 : verticalOffset
        preview.trackDelta = canMoveSelectedClips(trackDelta: trackDelta) ? trackDelta : 0
        clipDragPreview = preview
    }

    public func endClipDragPreview() {
        clipDragPreview = nil
    }

    @discardableResult
    public func moveClip(
        clipId: UUID,
        from sourceTrackId: UUID,
        to destinationTrackId: UUID,
        startTime: Double
    ) -> Bool {
        guard sourceTrackId != destinationTrackId,
              let sourceTrack = tracks.first(where: { $0.id == sourceTrackId }),
              let destinationTrack = tracks.first(where: { $0.id == destinationTrackId }),
              destinationTrack.kind.holdsAudioClips,
              let clip = sourceTrack.removeClipForTransfer(id: clipId) else {
            return false
        }

        clip.startTime = max(0.0, startTime)
        destinationTrack.restoreClip(clip)
        selectClip(trackId: destinationTrackId, clipId: clipId)
        return true
    }

    /// Deletes the selected time range, or else every selected clip.
    public func deleteSelectedClip() {
        guard !audioEngine.isRecording else { return }
        if timeSelection != nil {
            deleteTimeSelection()
        } else {
            deleteSelectedClips()
        }
    }

    public func splitSelectedClip() {
        if hasMIDISelection {
            splitSelectedMIDIClips()
            return
        }
        guard !audioEngine.isPlaying && !audioEngine.isRecording,
              let track = tracks.first(where: { $0.selectedClipId != nil }),
              let clipId = track.selectedClipId else { return }
        splitClip(trackId: track.id, clipId: clipId)
    }

    public func splitClip(trackId: UUID, clipId: UUID) {
        guard !audioEngine.isPlaying && !audioEngine.isRecording,
              let track = tracks.first(where: { $0.id == trackId }) else { return }
        let beforeEdit = makeClipEditSnapshot()
        track.selectedClipId = clipId
        if track.splitClip(id: clipId, at: audioEngine.currentTime) {
            undoStack.append(beforeEdit)
            redoStack.removeAll()
            updateHistoryAvailability()
            audioEngine.syncTracks(tracks, fxChannels: fxChannels)
        }
    }

    @discardableResult
    /// `onError` gets the message instead of an alert (external control).
    public func saveProject(onError: ((String) -> Void)? = nil) -> Bool {
        guard !audioEngine.isPlaying && !audioEngine.isRecordingLocked else { return false }
        guard let projectURL = currentProjectURL,
              let projectFolderURL else {
            return createNewProject()
        }

        let recordingsURL = projectFolderURL.appendingPathComponent("Recordings", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: recordingsURL, withIntermediateDirectories: true)
            audioEngine.recordingsDirectory = recordingsURL.standardizedFileURL
        } catch {
            (onError ?? presentProjectError)(String(localized: "Could not prepare project folder: \(error.localizedDescription)"))
            return false
        }

        let document = makeProjectDocument(projectFolderURL: projectFolderURL)
        do {
            try document.fileData().write(to: projectURL, options: .atomic)
            RecentProjects.shared.noteSaved(projectURL)
            autosave?.projectSaved(document)
            session.setProject(projectURL)
            return true
        } catch {
            (onError ?? presentProjectError)(String(localized: "Could not save project: \(error.localizedDescription)"))
            return false
        }
    }

    /// A file from a newer MyDAW: what this version does not know is not
    /// loaded, and would be gone once saved.
    private func confirmOpenNewerProject(_ url: URL) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "“\(url.lastPathComponent)” was saved by a newer version of MyDAW.")
        alert.informativeText = String(localized: "This version leaves out what it does not know. Saving the project here would lose it. Update MyDAW to open the project completely.")
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "Open Anyway"))
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// The open project as a project file holds it, for saves and autosaves.
    func makeProjectDocument(projectFolderURL: URL) -> ProjectDocument {
        ProjectDocument(
            pixelsPerSecond: Double(pixelsPerSecond),
            selectedTrackId: selectedTrackId,
            currentTime: audioEngine.currentTime,
            timelineScrollTime: timelineScrollTime,
            showsBeats: showsBeats,
            tempoMap: tempoMap,
            showsTempoTrack: showsTempoTrack,
            metronomeEnabled: audioEngine.metronomeEnabled,
            metronomeTimingOffsetMs: audioEngine.metronomeTimingOffsetMs,
            metronomeVolume: audioEngine.metronomeVolume,
            masterVolume: audioEngine.masterVolume,
            isMasterVolumeAutomationEnabled: audioEngine.masterAutomation.isVolumeAutomationEnabled,
            masterVolumeAutomation: audioEngine.masterAutomation.volumeAutomation,
            manualRecordingCompensationMs: audioEngine.manualRecordingCompensationMs,
            waveformVerticalScale: Double(waveformVerticalScale),
            trackHeightScale: Double(trackHeightScale),
            tracks: tracks.map { track in
                TrackDocument(
                    id: track.id,
                    kind: track.kind,
                    // MyDAW 5.1 and earlier show a take as an audio track:
                    // named after its track and muted, so that the takes
                    // do not all play there at once. Its R is saved with
                    // its track, its S not at all.
                    name: recordingName(for: track),
                    channelMode: track.channelMode,
                    inputChannelIndex: track.inputChannelIndex,
                    isRecordArmed: track.isRecordArmed && track.kind != .take,
                    isMuted: track.isMuted || track.kind == .take,
                    isSoloed: track.isSoloed && track.kind != .take,
                    isInputMonitoring: track.isInputMonitoring,
                    volume: track.volume,
                    pan: track.pan,
                    trackHeight: Double(track.trackHeight),
                    color: ColorDocument(color: track.color),
                    folderID: track.folderID,
                    selectedClipId: track.selectedClipId,
                    clips: track.clips.map { clip in
                        ClipDocument(
                            id: clip.id,
                            startTime: clip.startTime,
                            sourceStartTime: clip.sourceStartTime,
                            duration: clip.duration,
                            originalDuration: clip.originalDuration,
                            gainDB: clip.gainDB,
                            isMuted: clip.isMuted,
                            fadeInDuration: clip.fadeInDuration,
                            fadeOutDuration: clip.fadeOutDuration,
                            fadeInCurve: clip.fadeInCurve,
                            fadeOutCurve: clip.fadeOutCurve,
                            sourceTakeNumber: clip.sourceTakeNumber,
                            tempo: clip.tempo.map { ClipTempoDocument($0) { relativePath(for: $0, to: projectFolderURL) } },
                            filePath: relativePath(for: clip.fileURL, to: projectFolderURL)
                        )
                    },
                    plugins: track.plugins,
                    fxSends: track.fxSends,
                    instrument: track.instrument,
                    midiClips: track.midiClips.map { MIDIClipDocument(clip: $0) },
                    parentTrackID: track.parentTrackID,
                    outputBus: track.outputBus,
                    outputDestinationID: track.outputDestinationID,
                    areOutputChannelsHidden: track.areOutputChannelsHidden,
                    isVolumeAutomationEnabled: track.isVolumeAutomationEnabled,
                    volumeAutomation: track.volumeAutomation,
                    areTakesShown: track.areTakesShown,
                    armedTakeNumber: track.armedTake?.takeNumber
                )
            },
            folders: rows.enumerated().compactMap { position, row in
                row.folder.map { TrackFolderDocument(folder: $0, position: position) }
            },
            fxChannels: fxChannels.map { FXChannelDocument(channel: $0) },
            masterPlugins: masterPlugins,
            pluginStates: audioEngine.capturePluginStates(
                for: tracks.flatMap { $0.plugins.map(\.id) + [$0.instrument?.id].compactMap { $0 } }
                    + fxChannels.flatMap { $0.plugins.map(\.id) } + masterPlugins.map(\.id)
            ),
            punchRange: punchRange,
            songRange: songRange,
            chordTrack: chordTrack?.document,
            showsChordTrack: showsChordTrack,
            masterExportFileName: masterExportFileName,
            masterExportSettings: hasSavedMasterExportSettings ? masterExportSettings : nil,
            masterExportFolderPath: masterExportFolderURL.map { folder in
                folder.standardizedFileURL.path == projectFolderURL.standardizedFileURL.path
                    ? "."
                    : relativePath(for: folder, to: projectFolderURL)
            },
            sampleRate: audioEngine.deviceSampleRate,
            fadeSettings: fadeSettings == ClipFadeSettings() ? nil : fadeSettings,
            araEdits: Set(tracks.flatMap { $0.clips.compactMap(\.tempo?.ara) }).sorted { $0.id < $1.id }
        )
    }

    /// Whether an autosave may be made now: stopped, with nothing going on
    /// that is changing the project or waits for an answer.
    var canAutosave: Bool {
        isProjectOpen && !isRelaunching
            && !audioEngine.isPlaying && !audioEngine.isRecordPass && !audioEngine.isRecordingLocked
            && !isExportingMasterMix && !audioEngine.isRenderingOffline && !isOptimizingRecordings
            && clipEditHoldDepth == 0 && NSEvent.pressedMouseButtons == 0
            && NSApp.modalWindow == nil && !NSApp.windows.contains { $0.attachedSheet != nil }
    }

    func showAutosaveFailure() {
        showBriefMessage(String(localized: "The project could not be autosaved. Check the disk of the project folder."), seconds: 4)
    }

    public func saveProjectAndShowConfirmation() {
        guard saveProject() else { return }
        showSaveConfirmation()
    }

    private func showSaveConfirmation() {
        showBriefMessage(String(localized: "Project saved."), seconds: 2)
    }

    /// Shows a message over the window for a moment, without stopping work.
    private func showBriefMessage(_ message: String, seconds: UInt64) {
        saveConfirmationTask?.cancel()
        saveConfirmationMessage = message
        saveConfirmationTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.saveConfirmationMessage = nil
        }
    }

    /// Saves the project under a new name in the same folder, so it keeps
    /// using that folder's Recordings. Asks only for the name; the folder
    /// cannot be changed.
    public func saveProjectAs() {
        guard isProjectOpen, !audioEngine.isPlaying, !audioEngine.isRecordingLocked,
              let oldURL = currentProjectURL else { return }
        let folderURL = oldURL.deletingLastPathComponent()

        let nameField = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        nameField.stringValue = oldURL.deletingPathExtension().lastPathComponent
        let alert = NSAlert()
        alert.messageText = String(localized: "Save Project As")
        alert.informativeText = String(localized: "Enter a new project name. The project is saved in the same folder:\n\(folderURL.path)")
        alert.accessoryView = nameField
        alert.addButton(withTitle: String(localized: "Save"))
        let cancelButton = alert.addButton(withTitle: String(localized: "Cancel"))
        cancelButton.keyEquivalent = "\u{1b}"
        alert.window.initialFirstResponder = nameField
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        var name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.lowercased().hasSuffix(".mydaw") {
            name = String(name.dropLast(".mydaw".count))
        }
        guard !name.isEmpty, !name.hasPrefix("."),
              name.rangeOfCharacter(from: CharacterSet(charactersIn: "/:")) == nil else {
            presentProjectError(String(localized: "The name cannot be empty, start with “.”, or contain “/” or “:”."))
            return
        }

        let newURL = folderURL.appendingPathComponent("\(name).mydaw")
        if newURL.standardizedFileURL.path != oldURL.standardizedFileURL.path,
           FileManager.default.fileExists(atPath: newURL.path) {
            let replace = NSAlert()
            replace.messageText = String(localized: "\(newURL.lastPathComponent) already exists. Do you want to replace it?")
            replace.informativeText = String(localized: "The other project is replaced. Its recordings stay in the Recordings folder.")
            replace.alertStyle = .warning
            replace.addButton(withTitle: String(localized: "Replace"))
            let keepButton = replace.addButton(withTitle: String(localized: "Cancel"))
            keepButton.keyEquivalent = "\u{1b}"
            guard replace.runModal() == .alertFirstButtonReturn else { return }
        }

        currentProjectURL = newURL
        if saveProject() {
            showSaveConfirmation()
        } else {
            currentProjectURL = oldURL
        }
    }

    /// After an audio device or sample-rate change: asks whether to save, then
    /// relaunches MyDAW (reopening the current project) so every track path
    /// and plugin is rebuilt for the new device.
    public func promptRestartForAudioSettings() {
        // First: neither saving nor the new settings work while it runs.
        stopAndFinishRecording()
        let alert = NSAlert()
        alert.messageText = String(localized: "Restart MyDAW to apply the new settings?")
        alert.informativeText = String(localized: "MyDAW needs to restart for the new audio device, sample rate or language to take effect. Save the project before restarting?")
        alert.alertStyle = .informational
        alert.addButton(withTitle: String(localized: "Save and Restart"))
        alert.addButton(withTitle: String(localized: "Restart Without Saving"))

        // No Cancel: the new settings are already applied to the devices and
        // the engine, and MyDAW does not work with them until it restarts.
        // A failed save asks again.
        while alert.runModal() == .alertFirstButtonReturn, isProjectOpen, !saveProject() {}
        relaunch(projectURL: isProjectOpen ? currentProjectURL : nil, sampleRate: audioEngine.deviceSampleRate)
    }

    private var hungExportAlert: NSAlert?
    private var renderEndEventMonitor: Any?
    private var renderStallEventMonitor: Any?
    private var renderStallAlert: NSAlert?

    /// Set while relaunching: the project was already saved or discarded.
    private var skipsQuitConfirmation = false

    /// Asked for every quit (menu, ⌘Q, closing the window). Returns false
    /// when the user cancels or saving fails.
    public func confirmQuit() -> Bool {
        guard isProjectOpen, !skipsQuitConfirmation else { return true }

        let alert = NSAlert()
        alert.messageText = String(localized: "Save changes to MyDAW?")
        alert.informativeText = String(localized: "Do you want to save the project before quitting MyDAW?")
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "Save"))
        alert.addButton(withTitle: String(localized: "Don't Save"))
        alert.addButton(withTitle: String(localized: "Cancel"))

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            stopAndFinishRecording()
            guard !audioEngine.isPlaying, !audioEngine.isRecordingLocked else {
                presentProjectError(String(localized: "Stop playback or recording first."))
                return false
            }
            return saveProject()
        case .alertSecondButtonReturn:
            return true
        default:
            return false
        }
    }

    /// Stops the transport for a save, with the recording's clips complete
    /// when it returns. An export is left alone.
    func stopAndFinishRecording() {
        guard !isExportingMasterMix else { return }
        showsMessagesAtOnce = true
        defer { showsMessagesAtOnce = false }
        audioEngine.stop(tracks: tracks)
        audioEngine.finishRecordingNow()
    }

    /// The project file and sample rate MyDAW was relaunched with.
    private var launchProjectPath: String?
    private let launchSampleRate: Double?

    /// The autosave whose content the launch project is opened with.
    private let launchAutosavePath: String?

    /// Reads the project file, `--recover <autosave>` and `--sample-rate`
    /// passed by `relaunch`. The rate is the explicit one if given, else the
    /// one saved in the file that is opened.
    private static func launchArguments() -> (projectPath: String?, autosavePath: String?, sampleRate: Double?) {
        var arguments = Array(CommandLine.arguments.dropFirst())
        func takeValue(after flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
            defer { arguments.removeSubrange(index...(index + 1)) }
            return arguments[index + 1]
        }
        // Taken out first: it ends in .mydaw too.
        let autosavePath = takeValue(after: "--recover")
        let explicitRate = takeValue(after: "--sample-rate").flatMap(Double.init).flatMap { $0 > 0 ? $0 : nil }
        let projectPath = arguments.first(where: { $0.hasSuffix(".mydaw") })
            .map { URL(fileURLWithPath: $0).standardizedFileURL.path.precomposedStringWithCanonicalMapping }
        if let explicitRate {
            return (projectPath, autosavePath, explicitRate)
        }
        guard let contentPath = autosavePath ?? projectPath,
              let data = FileManager.default.contents(atPath: contentPath),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rate = (object["sampleRate"] as? NSNumber)?.doubleValue, rate > 0 else {
            return (projectPath, autosavePath, nil)
        }
        return (projectPath, autosavePath, rate)
    }

    /// Keeps the session record saying what MyDAW is doing.
    func updateSessionActivity() {
        guard let record = session.record else { return }
        if audioEngine.isRecordPass || audioEngine.isRecordingLocked {
            session.setActivity(.recording)
        } else if audioEngine.isPlaying {
            session.setActivity(.playing)
        } else if record.activity == .opening {
            // Until the plug-ins have run for a moment: one that crashes on
            // its settings does so about now.
            let now = ProcessInfo.processInfo.systemUptime
            if audioEngine.arePluginsLoading(tracks: tracks, fxChannels: fxChannels) {
                sessionSettlesAt = nil
            } else if let sessionSettlesAt {
                if now >= sessionSettlesAt { session.setActivity(.stopped) }
            } else {
                sessionSettlesAt = now + 5.0
            }
        } else {
            session.setActivity(.stopped)
        }
    }

    /// Once the window is up: reports an abnormal end of the last session, or
    /// else opens the project given at launch.
    func reportAbnormalEndOrOpenLaunchProject() {
        guard let record = pendingRecovery else {
            openLaunchProject()
            return
        }
        Task { @MainActor in
            // A sheet, never a modal alert: hidden behind other windows, that
            // would keep MyDAW from quitting.
            while true {
                if !isShowingStartupLog, NSApp.modalWindow == nil,
                   let window = UpdateChecker.mainWindow, window.attachedSheet == nil {
                    let plan = RecoveryPlan(record: record)
                    let (alert, buttons) = RecoveryReport.alert(for: plan)
                    NSApp.activate(ignoringOtherApps: true)
                    let response = await alert.beginSheetModal(for: window)
                    let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                    // Closed without an answer (MyDAW quits): asked again.
                    guard buttons.indices.contains(index) else { return }
                    finishRecovery(plan, choice: buttons[index])
                    return
                }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
    }

    private func finishRecovery(_ plan: RecoveryPlan, choice: RecoveryPlan.Choice) {
        session.removeAbandoned()
        pendingRecovery = nil
        let projectURL = plan.record.projectURL
        let folderURL = projectURL.deletingLastPathComponent()
        switch choice {
        case .restore:
            loadProject(from: projectURL, projectFolderURL: folderURL, autosaveURL: plan.autosave?.url)
        case .openSaved:
            loadProject(from: projectURL, projectFolderURL: folderURL)
        case .dontOpen:
            if urlToOpenAfterRecovery == nil { openLaunchProject() }
        }
        if let url = urlToOpenAfterRecovery {
            urlToOpenAfterRecovery = nil
            openProjectFile(url)
        }
    }

    /// Opens the project given at launch, once the window is up.
    private func openLaunchProject() {
        guard let launchProjectPath else { return }
        let url = URL(fileURLWithPath: launchProjectPath)
        if let launchAutosavePath {
            loadProject(from: url, projectFolderURL: url.deletingLastPathComponent(), autosaveURL: URL(fileURLWithPath: launchAutosavePath))
        } else {
            openFile(url)
        }
    }

    /// Opens a project file the user chose. An autosave opens as the project
    /// it was made from, after asking.
    private func openFile(_ url: URL) {
        guard let source = AutosaveFiles.source(of: url) else {
            loadProject(from: url, projectFolderURL: url.deletingLastPathComponent())
            return
        }
        guard confirmOpeningAutosave(source) else { return }
        loadProject(from: source.projectURL, projectFolderURL: source.projectURL.deletingLastPathComponent(), autosaveURL: url)
    }

    private func confirmOpeningAutosave(_ source: (projectURL: URL, date: Date)) -> Bool {
        let name = source.projectURL.deletingPathExtension().lastPathComponent
        let date = source.date.formatted(date: .long, time: .standard)
        let alert = NSAlert()
        alert.messageText = String(localized: "Open an autosave of “\(name)”?")
        alert.informativeText = String(localized: "The project opens as it was autosaved at \(date). The project file does not change until you save.")
        alert.addButton(withTitle: String(localized: "Open"))
        let cancelButton = alert.addButton(withTitle: String(localized: "Cancel"))
        cancelButton.keyEquivalent = "\u{1b}"
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Posted by a relaunched MyDAW once its window is up, with the old
    /// process's ID as the object.
    private static let relaunchedNotification = Notification.Name("com.tokada.MyDAW.relaunched")

    /// Starts a fresh copy of MyDAW, passing the project file to open and
    /// the sample rate to run at, then quits. The rate is set before the new
    /// engine first starts. This window stays on screen until the new one is
    /// up, so the screen does not go blank in between; this process's audio
    /// is shut down first, leaving the devices for the new one to put back.
    /// With `autosaveURL` the project is opened with that autosave's content.
    private func relaunch(projectURL: URL?, sampleRate: Double?, autosaveURL: URL? = nil) {
        let pid = ProcessInfo.processInfo.processIdentifier
        var launchArguments: [String] = []
        if let projectPath = projectURL?.path,
           FileManager.default.fileExists(atPath: autosaveURL?.path ?? projectPath) {
            launchArguments.append(projectPath)
            if let autosaveURL {
                launchArguments += ["--recover", autosaveURL.path]
            }
        }
        if let sampleRate {
            launchArguments += ["--sample-rate", String(Int(sampleRate.rounded()))]
        }
        launchArguments += audioEngine.originalDeviceSettingsArguments()
        launchArguments += ["--parent-pid", String(pid)]

        session.end()
        audioEngine.shutdown(restoresDevices: false)
        // The new copy takes over the external-control socket and the chat.
        ChatCenter.shared.shutdown()
        ControlCenter.shared.shutdown()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-n", Bundle.main.bundleURL.path, "--args"] + launchArguments
        do {
            try process.run()
        } catch {
            // The audio is already down: put the devices back and quit.
            audioEngine.restoreOriginalDeviceSettings()
            presentProjectError(String(localized: "MyDAW could not restart itself. Please quit and reopen it manually.\n\n\(error.localizedDescription)"))
            skipsQuitConfirmation = true
            NSApp.terminate(nil)
            return
        }
        skipsQuitConfirmation = true
        isRelaunching = true
        for window in NSApp.windows {
            window.ignoresMouseEvents = true
        }
        // Keys too (Space, menu shortcuts): this process's audio is down.
        relaunchEventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .keyUp, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        ) { _ in nil }
        var didQuit = false
        let quit = {
            guard !didQuit else { return }
            didQuit = true
            NSApp.terminate(nil)
        }
        DistributedNotificationCenter.default().addObserver(
            forName: Self.relaunchedNotification,
            object: String(pid),
            queue: .main
        ) { _ in quit() }
        // Quit anyway if the new copy never reports in.
        DispatchQueue.main.asyncAfter(deadline: .now() + 15.0) { quit() }
    }

    /// Set once `relaunch` has handed over to a new process: nothing may
    /// open a project or touch the audio any more.
    private(set) var isRelaunching = false
    private var relaunchEventMonitor: Any?

    /// Tells the MyDAW that relaunched this one that its window is up, so
    /// the old window can go.
    func notifyRelaunchingProcess() {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--parent-pid"), index + 1 < arguments.count else { return }
        let parentPID = arguments[index + 1]
        // A moment for the window to be drawn.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            DistributedNotificationCenter.default().postNotificationName(
                Self.relaunchedNotification,
                object: parentPID,
                userInfo: nil,
                deliverImmediately: true
            )
        }
    }

    public func loadProject() {
        guard !audioEngine.isPlaying && !audioEngine.isRecordingLocked else { return }
        let panel = NSOpenPanel()
        panel.title = String(localized: "Open MyDAW Project")
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [Self.projectFileType]
        panel.directoryURL = projectPanelStartDirectory
        guard panel.runModal() == .OK, let url = panel.url else { return }

        openFile(url)
    }

    /// Opens a project from the start screen's recent list.
    func openRecentProject(_ entry: RecentProject) {
        guard !audioEngine.isPlaying && !audioEngine.isRecordingLocked else { return }
        guard entry.exists else {
            presentProjectError(String(localized: "The project file could not be found:\n\(entry.path)"))
            return
        }
        loadProject(from: entry.url, projectFolderURL: entry.url.deletingLastPathComponent())
    }

    /// Opens a .mydaw file double-clicked in the Finder (or dropped on the
    /// Dock icon). An open project is offered for saving first.
    func openProjectFile(_ url: URL) {
        guard !isRelaunching else { return }
        guard pendingRecovery == nil else {
            urlToOpenAfterRecovery = url
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        let url = url.standardizedFileURL
        if isProjectOpen, currentProjectURL?.standardizedFileURL.path == url.path { return }
        guard !audioEngine.isPlaying && !audioEngine.isRecordingLocked else {
            presentProjectError(String(localized: "Stop playback and recording before opening another project."))
            return
        }
        let autosaveSource = AutosaveFiles.source(of: url)
        if let autosaveSource, !confirmOpeningAutosave(autosaveSource) { return }
        if isProjectOpen {
            let alert = NSAlert()
            alert.messageText = String(localized: "Save the current project before opening \(url.lastPathComponent)?")
            alert.alertStyle = .warning
            alert.addButton(withTitle: String(localized: "Save"))
            alert.addButton(withTitle: String(localized: "Don't Save"))
            let cancelButton = alert.addButton(withTitle: String(localized: "Cancel"))
            cancelButton.keyEquivalent = "\u{1b}"
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                guard saveProject() else { return }
            case .alertSecondButtonReturn:
                break
            default:
                return
            }
        }
        let projectURL = autosaveSource?.projectURL ?? url
        loadProject(from: projectURL, projectFolderURL: projectURL.deletingLastPathComponent(), autosaveURL: autosaveSource == nil ? nil : url)
    }

    /// The .mydaw file type, so the panels show and accept project files only.
    private static let projectFileType = UTType(filenameExtension: "mydaw", conformingTo: .data) ?? .data

    /// Where the New and Open panels start: the folder holding the last
    /// project's folder, so a new project gets a folder of its own beside it
    /// rather than sharing the last one's Recordings.
    private var projectPanelStartDirectory: URL? {
        guard let lastProjectURL = currentProjectURL ?? RecentProjects.shared.entries.first?.url else { return nil }
        return lastProjectURL.deletingLastPathComponent().deletingLastPathComponent()
    }

    /// Asks for the new project's file name and folder; the .mydaw file and
    /// its Recordings folder are created side by side in that folder.
    public func createNewProject() -> Bool {
        guard !audioEngine.isPlaying && !audioEngine.isRecordingLocked else { return false }
        // Open the panel expanded, so its New Folder button shows at once.
        UserDefaults.standard.set(true, forKey: "NSNavPanelExpandedStateForSaveMode")
        UserDefaults.standard.set(true, forKey: "NSNavPanelExpandedStateForSaveMode2")
        let panel = NSSavePanel()
        panel.title = String(localized: "New MyDAW Project")
        panel.message = String(localized: "The project file and its Recordings folder are created in the chosen folder.")
        panel.prompt = String(localized: "Create")
        panel.nameFieldStringValue = String(localized: "MyDAW Project")
        panel.allowedContentTypes = [Self.projectFileType]
        panel.canCreateDirectories = true
        panel.directoryURL = projectPanelStartDirectory
        guard panel.runModal() == .OK, let chosenURL = panel.url else { return false }

        let projectURL = chosenURL.pathExtension.lowercased() == "mydaw"
            ? chosenURL
            : chosenURL.appendingPathExtension("mydaw")
        let folderURL = projectURL.deletingLastPathComponent()
        do {
            let recordingsURL = folderURL.appendingPathComponent("Recordings", isDirectory: true)
            try FileManager.default.createDirectory(at: recordingsURL, withIntermediateDirectories: true)
            currentProjectURL = projectURL
            projectFolderURL = folderURL.standardizedFileURL
            audioEngine.recordingsDirectory = recordingsURL.standardizedFileURL
            // A new project starts from its own default export name.
            masterExportFileName = nil
            masterExportSettings = ExportSettings()
            hasSavedMasterExportSettings = false
            masterExportFolderURL = nil
            isProjectOpen = true
            session.begin(projectURL: projectURL, activity: .stopped)
            guard saveProject() else { return false }
            autosave?.projectSaved(makeProjectDocument(projectFolderURL: folderURL.standardizedFileURL), isNewlyOpened: true)
            return true
        } catch {
            presentProjectError(String(localized: "Could not create the Recordings folder: \(error.localizedDescription)"))
            return false
        }
    }

    /// Opens the project file `url`; with `autosaveURL`, that project with the
    /// content of one of its autosaves. The project file stays as it is until
    /// the user saves.
    public func loadProject(from url: URL, projectFolderURL: URL, autosaveURL: URL? = nil) {
        guard !isRelaunching else { return }
        do {
            let projectFolderURL = projectFolderURL.standardizedFileURL
            let recordingsURL = projectFolderURL.appendingPathComponent("Recordings", isDirectory: true)
            try FileManager.default.createDirectory(at: recordingsURL, withIntermediateDirectories: true)

            let document = try JSONDecoder().decode(ProjectDocument.self, from: Data(contentsOf: autosaveURL ?? url))
            guard document.version <= ProjectDocument.currentVersion || confirmOpenNewerProject(url) else { return }
            guard prepareSampleRate(for: document, at: url, autosaveURL: autosaveURL) else { return }
            // Before anything that a plug-in or a file could make fail.
            session.begin(projectURL: url, activity: .opening, recoveredFrom: autosaveURL)
            sessionSettlesAt = nil
            var restoredPluginIDs = Set<UUID>()
            func uniquePluginInstances(_ plugins: [TrackPluginDescriptor]) -> [TrackPluginDescriptor] {
                plugins.map { plugin in
                    if restoredPluginIDs.insert(plugin.id).inserted {
                        return plugin
                    }
                    return plugin.newInstance()
                }
            }
            func recordingURL(_ path: String) -> URL {
                let clipURL = resolveClipURL(path, relativeTo: projectFolderURL)
                return autosaveURL == nil ? clipURL : Self.movedRecordingURL(clipURL, recordingsURL: recordingsURL)
            }
            ARAClipHost.closeAll()
            let araEdits = document.araEditsByID
            Self.restoreMissingStretchedFiles(document.tracks.flatMap { track in
                track.clips.map { (recordingURL($0.filePath), $0.tempo?.tempo(araEdits: araEdits, url: recordingURL)) }
            })
            var restoredTracks: [AudioTrack] = []
            let takeNumbers = Self.takeNumbers(in: document.tracks)
            for (index, trackDocument) in document.tracks.enumerated() {
                let takeNumber = takeNumbers[index]
                // A take whose track is gone is an audio track.
                let kind = takeNumber != nil ? .take : (trackDocument.kind == .take ? .audio : trackDocument.kind)
                let isTake = kind == .take
                let track = AudioTrack(
                    id: trackDocument.id,
                    kind: kind,
                    name: takeNumber.map(AudioTrack.takeName) ?? trackDocument.name,
                    channelMode: trackDocument.channelMode,
                    inputChannelIndex: trackDocument.inputChannelIndex,
                    // A take has no controls of its own, whatever MyDAW 5.1
                    // or earlier did to it as an audio track.
                    isRecordArmed: !isTake && trackDocument.isRecordArmed,
                    isMuted: !isTake && trackDocument.isMuted,
                    isSoloed: !isTake && trackDocument.isSoloed,
                    isInputMonitoring: !isTake && trackDocument.isInputMonitoring,
                    volume: isTake ? 1.0 : trackDocument.volume,
                    pan: isTake ? 0.0 : trackDocument.pan,
                    trackHeight: CGFloat(trackDocument.trackHeight),
                    color: trackDocument.color.color,
                    instrument: trackDocument.instrument.flatMap { uniquePluginInstances([$0]).first },
                    plugins: isTake ? [] : uniquePluginInstances(trackDocument.plugins),
                    fxSends: isTake ? [] : trackDocument.fxSends,
                    parentTrackID: kind.isChild ? trackDocument.parentTrackID : nil,
                    outputBus: takeNumber ?? (kind.isChild ? trackDocument.outputBus : 0),
                    outputDestinationID: isTake ? nil : trackDocument.outputDestinationID
                )
                for clipDocument in trackDocument.clips {
                    let clip = AudioClip(id: clipDocument.id, startTime: clipDocument.startTime, fileURL: recordingURL(clipDocument.filePath))
                    clip.loadMetadata()
                    clip.setTrim(
                        startTime: clipDocument.startTime,
                        sourceStartTime: clipDocument.sourceStartTime,
                        duration: clipDocument.duration
                    )
                    clip.setGainDB(clipDocument.gainDB)
                    clip.isMuted = clipDocument.isMuted
                    clip.setFadeInDuration(clipDocument.fadeInDuration)
                    clip.setFadeOutDuration(clipDocument.fadeOutDuration)
                    clip.fadeInCurve = clipDocument.fadeInCurve
                    clip.fadeOutCurve = clipDocument.fadeOutCurve
                    clip.sourceTakeNumber = clipDocument.sourceTakeNumber
                    clip.tempo = clipDocument.tempo?.tempo(araEdits: araEdits, url: recordingURL)
                    track.restoreClip(clip)
                }
                if trackDocument.kind == .instrument {
                    track.replaceMIDIClips(trackDocument.midiClips.map { $0.makeClip() })
                }
                track.areOutputChannelsHidden = trackDocument.areOutputChannelsHidden
                track.isVolumeAutomationEnabled = !isTake && trackDocument.isVolumeAutomationEnabled
                track.volumeAutomation = isTake ? [] : trackDocument.volumeAutomation
                track.areTakesShown = trackDocument.areTakesShown
                track.selectedClipId = trackDocument.selectedClipId
                track.folderID = trackDocument.folderID
                restoredTracks.append(track)
            }

            // Folders go back to their places among the tracks; each place is
            // counted with the folders before it already in.
            var restoredRows = restoredTracks.map { ArrangerRow.track($0) }
            // A folder whose ID is already taken (an edited file) is left out:
            // rows must have unique IDs.
            var usedIDs = Set(restoredTracks.map(\.id))
            for folderDocument in document.folders.sorted(by: { $0.position < $1.position })
            where usedIDs.insert(folderDocument.id).inserted {
                restoredRows.insert(
                    .folder(folderDocument.makeFolder()),
                    at: min(max(0, folderDocument.position), restoredRows.count)
                )
            }
            rows = restoredRows
            restoreArmedTakes(from: document.tracks)
            applyFolderStates()
            validateGroups()
            fxChannels = document.fxChannels.map {
                FXChannel(
                    id: $0.id,
                    name: $0.name,
                    volume: $0.volume,
                    pan: $0.pan,
                    isMuted: $0.isMuted,
                    isSoloed: $0.isSoloed,
                    plugins: uniquePluginInstances($0.plugins),
                    color: $0.color.color
                )
            }
            masterPlugins = uniquePluginInstances(document.masterPlugins)
            punchRange = document.punchRange
            songRange = document.songRange
            chordTrack = document.chordTrack.map { ChordTrack(chords: $0.chords) }
            showsChordTrack = chordTrack != nil && document.showsChordTrack ?? true
            masterExportFileName = document.masterExportFileName
            masterExportSettings = document.masterExportSettings ?? ExportSettings()
            hasSavedMasterExportSettings = document.masterExportSettings != nil
            fadeSettings = document.fadeSettings ?? ClipFadeSettings()
            masterExportFolderURL = document.masterExportFolderPath.map {
                $0 == "." ? projectFolderURL : resolveClipURL($0, relativeTo: projectFolderURL)
            }
            audioEngine.setSavedPluginStates(document.pluginStates)
            let map = document.tempoMap?.map ?? TempoMap(bpm: document.bpm, meter: document.meter)
            audioEngine.setPunchRange(
                startTime: map.seconds(atBeat: punchRange.startBeat),
                endTime: map.seconds(atBeat: punchRange.endBeat),
                enabled: punchRange.enabled
            )
            applyRepeatRange()

            selectedTrackId = document.selectedTrackId
            showsBeats = document.showsBeats
            // Divided by everywhere on the timeline, so never 0 or negative.
            pixelsPerSecond = min(Self.maximumPixelsPerSecond, max(Self.minimumPixelsPerSecond, CGFloat(document.pixelsPerSecond)))
            audioEngine.currentTime = max(0.0, document.currentTime)
            isRestoringScrollPosition = true
            timelineScrollTime = max(0.0, document.timelineScrollTime)
            scrollRestoreRevision += 1
            audioEngine.tempoMap = map
            showsTempoTrack = document.showsTempoTrack ?? !map.isConstant
            audioEngine.metronomeEnabled = document.metronomeEnabled
            audioEngine.metronomeTimingOffsetMs = document.metronomeTimingOffsetMs
            audioEngine.metronomeVolume = document.metronomeVolume
            audioEngine.masterVolume = document.masterVolume
            audioEngine.masterAutomation.isVolumeAutomationEnabled = document.isMasterVolumeAutomationEnabled
            audioEngine.masterAutomation.volumeAutomation = document.masterVolumeAutomation
            audioEngine.updateMasterVolumeAutomation()
            audioEngine.manualRecordingCompensationMs = document.manualRecordingCompensationMs
            waveformVerticalScale = CGFloat(min(Self.maximumWaveformVerticalScale, max(1.0, document.waveformVerticalScale)))
            trackHeightScale = CGFloat(document.trackHeightScale)
            // An opened project is drawn at its zoom at once, not stretched.
            syncWaveformRender()
            currentProjectURL = url
            self.projectFolderURL = projectFolderURL
            audioEngine.recordingsDirectory = recordingsURL
            isProjectOpen = true
            RecentProjects.shared.noteOpened(url)
            settleARAClips()

            audioEngine.syncTracks(
                tracks,
                fxChannels: fxChannels,
                masterPlugins: masterPlugins
            )
            audioEngine.prepareForPluginGraphRestore()
            if autosaveURL == nil, let others = try? clipPathsOfOtherProjects() {
                deleteUnusedStretchedFiles(keeping: others.paths)
            }
            autosave?.projectSaved(makeProjectDocument(projectFolderURL: projectFolderURL), isNewlyOpened: true)
        } catch {
            presentProjectError(String(localized: "Could not open project: \(error.localizedDescription)"))
        }
    }

    /// Runs the project at its saved sample rate. The engine cannot change
    /// rate safely while running, so a project at another rate is opened in
    /// a relaunched MyDAW that sets the rate before its engine starts; false
    /// when that relaunch has begun. A rate the devices cannot run at is
    /// reported and the project plays at the current rate.
    private func prepareSampleRate(for document: ProjectDocument, at url: URL, autosaveURL: URL?) -> Bool {
        let currentRate = audioEngine.hardwareSampleRate
        // Compared precomposed: the same path can come decomposed from a
        // panel or the Finder (the Drive folder name has voiced kana).
        let isLaunchProject = url.standardizedFileURL.path.precomposedStringWithCanonicalMapping == launchProjectPath
        if isLaunchProject {
            // Opened once in this process; a later reopen is checked again.
            launchProjectPath = nil
        }
        let wantedRate = isLaunchProject ? (launchSampleRate ?? document.sampleRate) : document.sampleRate
        guard let wantedRate, abs(wantedRate - currentRate) > 0.5 else { return true }
        // A process launched to run at this rate has already tried it:
        // relaunching again could loop when the device does not switch.
        let alreadyTried = launchSampleRate.map { abs($0 - wantedRate) <= 0.5 } ?? false
        if !isLaunchProject, !alreadyTried, audioEngine.supportsSampleRate(wantedRate) {
            relaunch(projectURL: url, sampleRate: wantedRate, autosaveURL: autosaveURL)
            return false
        }
        presentProjectError(String(localized: "The audio device could not be set to the project's sample rate of \(Int(wantedRate.rounded())) Hz. The project plays at \(Int(currentRate.rounded())) Hz."))
        return true
    }

    private func relativePath(for fileURL: URL, to projectFolderURL: URL) -> String {
        let standardizedFilePath = fileURL.standardizedFileURL.path
        let standardizedFolderPath = projectFolderURL.standardizedFileURL.path.hasSuffix("/")
            ? projectFolderURL.standardizedFileURL.path
            : projectFolderURL.standardizedFileURL.path + "/"
        if standardizedFilePath.hasPrefix(standardizedFolderPath) {
            return String(standardizedFilePath.dropFirst(standardizedFolderPath.count))
        }
        return standardizedFilePath
    }

    /// A recording an autosave uses may since have been moved to the Unused
    /// folder, where it keeps its name.
    private static func movedRecordingURL(_ url: URL, recordingsURL: URL) -> URL {
        guard !FileManager.default.fileExists(atPath: url.path),
              url.deletingLastPathComponent().path == recordingsURL.standardizedFileURL.path else { return url }
        let moved = recordingsURL.appendingPathComponent("Unused", isDirectory: true).appendingPathComponent(url.lastPathComponent)
        return FileManager.default.fileExists(atPath: moved.path) ? moved.standardizedFileURL : url
    }

    private func resolveClipURL(_ path: String, relativeTo projectFolderURL: URL) -> URL {
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path).standardizedFileURL
        }
        return projectFolderURL.appendingPathComponent(path).standardizedFileURL
    }

    // MARK: Unused recordings

    public var canMoveUnusedRecordings: Bool {
        isProjectOpen && !audioEngine.isPlaying && !audioEngine.isRecording && !audioEngine.hasPendingRecording
    }

    /// Moves the WAV files directly in the project's Recordings folder that no
    /// clip or clipboard entry uses into Recordings/Unused, then lists them.
    /// Other .mydaw files in the same folder share that Recordings folder, so
    /// the files their clips use are kept too.
    /// A deleted take is still in the Undo history, so it counts as unused;
    /// when a moved file was in that history, the history is cleared so Undo
    /// never brings back a clip whose file has gone.
    public func moveUnusedRecordings() {
        guard canMoveUnusedRecordings else { return }
        // Decided on the open project, so it is saved first: otherwise files
        // the last saved version still uses could be moved.
        let confirmation = NSAlert()
        confirmation.messageText = String(localized: "The project needs to be saved")
        confirmation.informativeText = String(localized: "The project will be saved before proceeding.\nThe last recording clip move cannot be undone (⌘Z).")
        confirmation.alertStyle = .informational
        confirmation.addButton(withTitle: String(localized: "Save Project and Continue"))
        let cancelButton = confirmation.addButton(withTitle: String(localized: "Cancel"))
        cancelButton.keyEquivalent = "\u{1b}"
        guard confirmation.runModal() == .alertFirstButtonReturn, saveProject() else { return }

        let fileManager = FileManager.default
        let recordingsURL = audioEngine.recordingsDirectory.standardizedFileURL
        let unusedURL = recordingsURL.appendingPathComponent("Unused", isDirectory: true)

        func key(_ url: URL) -> String {
            url.standardizedFileURL.resolvingSymlinksInPath().path
        }
        func recordings(_ file: URL, _ tempo: ClipTempo?) -> [String] {
            ([file] + (tempo?.rendered.map { [$0.original] + $0.together } ?? [])).map(key)
        }
        var usedPaths = Set(tracks.flatMap { $0.clips.flatMap { recordings($0.fileURL, $0.tempo) } })
        usedPaths.formUnion(clipboard.flatMap { recordings($0.fileURL, $0.tempo) })
        let otherProjectCount: Int
        do {
            let otherPaths = try clipPathsOfOtherProjects()
            otherProjectCount = otherPaths.projectCount
            usedPaths.formUnion(otherPaths.paths.map { key($0) })
        } catch let error as OtherProjectReadError {
            presentProjectError(String(localized: "Could not read the project \(error.fileName) in the same folder, so no files were moved.\n\n\(error.reason)"))
            return
        } catch {
            presentProjectError(String(localized: "Could not read the project folder.\n\n\(error.localizedDescription)"))
            return
        }
        var historyPaths = Set<String>()
        for snapshot in undoStack + redoStack {
            for clips in snapshot.clipsByTrack.values {
                historyPaths.formUnion(clips.flatMap { recordings($0.fileURL, $0.tempo) })
            }
        }

        let candidates: [URL]
        do {
            candidates = try fileManager.contentsOfDirectory(
                at: recordingsURL,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            )
            .filter { url in
                url.pathExtension.lowercased() == "wav" &&
                    (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true &&
                    !usedPaths.contains(key(url))
            }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        } catch {
            presentProjectError(String(localized: "Could not read the Recordings folder.\n\n\(error.localizedDescription)"))
            return
        }

        guard let result = moveToUnusedFolder(candidates, unusedURL: unusedURL) else { return }
        let (moved, failed) = (result.moved, result.failed)
        let movedPaths = Set(result.movedSources.map { key($0) })
        let clearsHistory = !movedPaths.isDisjoint(with: historyPaths)
        if clearsHistory {
            undoStack.removeAll()
            redoStack.removeAll()
            updateHistoryAvailability()
        }
        presentUnusedRecordingsResult(
            moved: moved,
            failed: failed,
            unusedURL: unusedURL,
            clearedHistory: clearsHistory,
            otherProjectCount: otherProjectCount
        )
    }

    /// Moves `urls` into `unusedURL`, never overwriting a file of the same
    /// name there. Nil (after reporting) when the folder cannot be made.
    private func moveToUnusedFolder(
        _ urls: [URL],
        unusedURL: URL
    ) -> (moved: [String], failed: [String], movedSources: [URL])? {
        guard !urls.isEmpty else { return ([], [], []) }
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: unusedURL, withIntermediateDirectories: true)
        } catch {
            presentProjectError(String(localized: "Could not create the Unused folder.\n\n\(error.localizedDescription)"))
            return nil
        }
        var moved: [String] = []
        var failed: [String] = []
        var movedSources: [URL] = []
        for url in urls {
            var destination = unusedURL.appendingPathComponent(url.lastPathComponent)
            var suffix = 2
            while fileManager.fileExists(atPath: destination.path) {
                let base = url.deletingPathExtension().lastPathComponent
                destination = unusedURL.appendingPathComponent("\(base)_\(suffix).\(url.pathExtension)")
                suffix += 1
            }
            do {
                try fileManager.moveItem(at: url, to: destination)
                moved.append(destination.lastPathComponent)
                movedSources.append(url)
            } catch {
                failed.append(url.lastPathComponent)
            }
        }
        return (moved, failed, movedSources)
    }

    // MARK: Optimize recordings

    public var canOptimizeRecordings: Bool { canMoveUnusedRecordings }

    /// One file "Optimize Recordings" writes: the frames of a source file
    /// that one or more clips play, in the format they need.
    private struct RecordingExtract: Hashable {
        let sourcePath: String
        let frames: Range<AVAudioFramePosition>
        let channelCount: AVAudioChannelCount
        let sampleRate: Double
        let bitDepth: Int
        let isFloat: Bool
    }

    /// Rewrites the project's clips to play files holding only the part they
    /// play: one file per clip, shared by clips that play the same part of
    /// the same file. Each file is converted down to the current sample rate
    /// (never up) and to 16-bit or 24-bit integer; a clip on a mono track
    /// gets a mono file. Each of these three is chosen in the confirmation
    /// (all on by default). Source files no clip uses any more are moved to
    /// Recordings/Unused. Not done when other projects share the folder,
    /// since their clips would lose their files.
    public func optimizeRecordings() {
        guard canOptimizeRecordings else { return }
        let otherProjects = otherProjectFileNames()
        guard otherProjects.isEmpty else {
            let alert = NSAlert()
            alert.messageText = String(localized: "Recordings cannot be optimized")
            alert.informativeText = String(localized: "Other projects in the same folder share the Recordings folder, and their clips would lose their files.\n\n\(otherProjects.joined(separator: "\n"))")
            alert.alertStyle = .warning
            alert.addButton(withTitle: String(localized: "OK"))
            alert.runModal()
            return
        }

        let confirmation = NSAlert()
        confirmation.messageText = String(localized: "Optimize recordings to minimum size?")
        confirmation.informativeText = String(localized: "Optimizes the recording files in the Recordings folder.\nRemoves the trimmed parts that are not played and creates a recording file for each clip. Following the current project settings, files are converted to the smallest format that keeps the sound quality.\nRecording files that are no longer used are moved to the Unused folder.")
        let targetSampleRate = audioEngine.hardwareSampleRate
        func checkbox(_ title: String) -> NSButton {
            let button = NSButton(checkboxWithTitle: title, target: nil, action: nil)
            button.state = .on
            return button
        }
        let sampleRateCheckbox = checkbox(String(localized: "Down-convert the sample rate (to \(Int(targetSampleRate.rounded())) Hz)"))
        let bitDepthCheckbox = checkbox(String(localized: "Down-convert the bit depth (to 24-bit)"))
        let channelCheckbox = checkbox(String(localized: "Down-convert the channels (stereo to mono on mono tracks)"))
        let noUpConversion = NSTextField(wrappingLabelWithString: String(localized: "Nothing is converted up. Files at or below the current project settings keep their original values."))
        noUpConversion.font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        noUpConversion.textColor = .secondaryLabelColor
        noUpConversion.preferredMaxLayoutWidth = 300
        noUpConversion.widthAnchor.constraint(equalToConstant: 300).isActive = true
        let warning = NSTextField(labelWithString: String(localized: "This cannot be undone. Do you want to continue?"))
        warning.font = NSFont.boldSystemFont(ofSize: NSFont.smallSystemFontSize)
        let options = NSStackView(views: [sampleRateCheckbox, bitDepthCheckbox, channelCheckbox, noUpConversion, warning])
        options.orientation = .vertical
        options.alignment = .leading
        options.spacing = 6
        options.setCustomSpacing(12, after: noUpConversion)
        options.frame.size = options.fittingSize
        confirmation.accessoryView = options
        confirmation.alertStyle = .warning
        confirmation.addButton(withTitle: String(localized: "Optimize"))
        let cancelButton = confirmation.addButton(withTitle: String(localized: "Cancel"))
        cancelButton.keyEquivalent = "\u{1b}"
        guard confirmation.runModal() == .alertFirstButtonReturn, saveProject() else { return }
        let reducesSampleRate = sampleRateCheckbox.state == .on
        let reducesBitDepth = bitDepthCheckbox.state == .on
        let reducesChannels = channelCheckbox.state == .on

        let fileManager = FileManager.default
        let recordingsURL = audioEngine.recordingsDirectory.standardizedFileURL
        func key(_ url: URL) -> String {
            url.standardizedFileURL.resolvingSymlinksInPath().path
        }
        func fileSize(_ path: String) -> Int64 {
            ((try? fileManager.attributesOfItem(atPath: path)[.size]) as? NSNumber)?.int64Value ?? 0
        }
        let sizeBefore = Set(tracks.flatMap { $0.clips.map { key($0.fileURL) } }).reduce(0) { $0 + fileSize($1) }

        var infos: [String: ClipAudioProcessing.FileInfo] = [:]
        var extracts: [RecordingExtract] = []
        var extractIndex: [RecordingExtract: Int] = [:]
        var rewrites: [(clip: AudioClip, extract: Int, sourceStartTime: Double)] = []
        var unreadable: [String] = []
        for track in tracks {
            // A stretched copy and the recording it is made from stay as they
            // are, also when a plug-in's edits cannot be played here.
            for clip in track.clips where clip.tempo?.rendered == nil && clip.tempo?.ara == nil {
                let path = key(clip.fileURL)
                guard let info = infos[path] ?? (try? ClipAudioProcessing.fileInfo(clip.fileURL)),
                      info.sampleRate > 0 else {
                    unreadable.append(clip.fileURL.lastPathComponent)
                    continue
                }
                infos[path] = info
                guard case .extract(let plan) = ClipAudioProcessing.extractDecision(
                    for: info,
                    sourceStartTime: clip.sourceStartTime,
                    duration: clip.duration,
                    isMonoTrack: track.channelMode == .mono,
                    targetSampleRate: targetSampleRate,
                    reducesSampleRate: reducesSampleRate,
                    reducesBitDepth: reducesBitDepth,
                    reducesChannels: reducesChannels
                ) else { continue }
                let extract = RecordingExtract(
                    sourcePath: path,
                    frames: plan.frames,
                    channelCount: plan.channelCount,
                    sampleRate: plan.sampleRate,
                    bitDepth: plan.bitDepth,
                    isFloat: plan.isFloat
                )
                let index = extractIndex[extract] ?? {
                    extracts.append(extract)
                    extractIndex[extract] = extracts.count - 1
                    return extracts.count - 1
                }()
                rewrites.append((clip, index, plan.sourceStartTime))
            }
        }

        guard !extracts.isEmpty else {
            let alert = NSAlert()
            alert.messageText = String(localized: "Recordings are already optimized")
            alert.informativeText = String(localized: "Every clip already plays a file of the minimum size.")
            if !unreadable.isEmpty {
                alert.accessoryView = listAccessoryView([String(localized: "Could not be read:")] + unreadable)
            }
            alert.addButton(withTitle: String(localized: "OK"))
            alert.runModal()
            return
        }

        // "Optimized_001.wav", "Optimized_002.wav", … An empty file holds
        // each name, so the next name skips it; the writer then replaces it.
        var destinations: [URL] = []
        for _ in extracts {
            let url = RecordingFileName.nextURL(in: recordingsURL, stem: "Optimized")
            guard fileManager.createFile(atPath: url.path, contents: nil) else {
                destinations.forEach { try? fileManager.removeItem(at: $0) }
                presentProjectError(String(localized: "Could not optimize the recordings. No files were changed.\n\n\(url.lastPathComponent)"))
                return
            }
            destinations.append(url)
        }

        let progress = RecordingOptimizeProgress(total: extracts.count)
        let jobs = Array(zip(extracts, destinations))
        let work = Task.detached(priority: .userInitiated) {
            for (index, (extract, destination)) in jobs.enumerated() {
                try ClipAudioProcessing.writeExtract(
                    from: URL(fileURLWithPath: extract.sourcePath),
                    frames: extract.frames,
                    channelCount: extract.channelCount,
                    sampleRate: extract.sampleRate,
                    bitDepth: extract.bitDepth,
                    isFloat: extract.isFloat,
                    to: destination
                )
                await progress.update(done: index + 1)
            }
        }
        progress.onCancel = { work.cancel() }
        isOptimizingRecordings = true
        defer { isOptimizingRecordings = false }
        Task { @MainActor in
            do {
                try await work.value
            } catch {
                progress.error = error
            }
            NSApp.stopModal()
        }
        NSApp.runModal(for: progress.panel)
        progress.panel.orderOut(nil)

        if let error = progress.error {
            destinations.forEach { try? fileManager.removeItem(at: $0) }
            if !(error is CancellationError) {
                presentProjectError(String(localized: "Could not optimize the recordings. No files were changed.\n\n\(error.localizedDescription)"))
            }
            return
        }

        for rewrite in rewrites {
            let clip = rewrite.clip
            let fadeIn = clip.fadeInDuration
            let fadeOut = clip.fadeOutDuration
            // Trimmed first: loading the new file clamps the duration to
            // what follows the source start.
            // The new file begins later in the recording.
            clip.tempo?.origin += clip.sourceStartTime - rewrite.sourceStartTime
            clip.setTrim(startTime: clip.startTime, sourceStartTime: rewrite.sourceStartTime, duration: clip.duration)
            clip.replaceFile(with: destinations[rewrite.extract])
            clip.setFadeInDuration(fadeIn)
            clip.setFadeOutDuration(fadeOut)
        }
        // Both still point at the replaced files.
        undoStack.removeAll()
        redoStack.removeAll()
        updateHistoryAvailability()
        clipboard.removeAll()
        audioEngine.syncTracks(tracks, fxChannels: fxChannels)
        var saveError = ""
        guard saveProject(onError: { saveError = $0 }) else {
            // The file on disk still names the original recordings.
            let message = String(localized: "The original recordings were left in place, since the project could not be saved. Save the project again; the files can then be moved with \"Move Unused Recordings to Unused Folder\".")
            presentProjectError(saveError.isEmpty ? message : message + "\n\n" + saveError)
            return
        }

        let usedPaths = Set(tracks.flatMap { track in
            track.clips.flatMap { clip in ([clip.fileURL] + (clip.tempo?.rendered.map { [$0.original] + $0.together } ?? [])).map(key) }
        })
        let recordingsPath = key(recordingsURL)
        let replaced = Set(extracts.map(\.sourcePath))
            .filter { !usedPaths.contains($0) && URL(fileURLWithPath: $0).deletingLastPathComponent().path == recordingsPath }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { URL(fileURLWithPath: $0) }
        let unusedURL = recordingsURL.appendingPathComponent("Unused", isDirectory: true)
        let moveResult = moveToUnusedFolder(replaced, unusedURL: unusedURL)
        let sizeAfter = usedPaths.reduce(0) { $0 + fileSize($1) }

        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        let alert = NSAlert()
        alert.messageText = String(localized: "Recordings optimized")
        alert.informativeText = String(localized: "Created \(extracts.count) recording files.\nTotal size: \(formatter.string(fromByteCount: sizeBefore)) → \(formatter.string(fromByteCount: sizeAfter))")
        var lines: [String] = []
        if let moveResult, !moveResult.moved.isEmpty {
            lines += [String(localized: "Moved to the Unused folder:")] + moveResult.moved + [""]
        }
        if let moveResult, !moveResult.failed.isEmpty {
            lines += [String(localized: "Could not be moved:")] + moveResult.failed + [""]
        }
        if !unreadable.isEmpty {
            lines += [String(localized: "Could not be read:")] + unreadable + [""]
        }
        lines.append(String(localized: "The Undo history and the clipboard were cleared."))
        alert.accessoryView = listAccessoryView(lines)
        alert.addButton(withTitle: String(localized: "OK"))
        alert.runModal()
    }

    /// The other .mydaw files in this project's folder.
    private func otherProjectFileNames() -> [String] {
        guard let projectFolderURL else { return [] }
        let currentPath = currentProjectURL?.standardizedFileURL.path
        let files = (try? FileManager.default.contentsOfDirectory(
            at: projectFolderURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
        return files
            .filter { $0.pathExtension.lowercased() == "mydaw" && $0.standardizedFileURL.path != currentPath }
            .map(\.lastPathComponent)
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private struct OtherProjectReadError: Error {
        let fileName: String
        let reason: String
    }

    /// The clip files used by the other .mydaw files in this project's folder.
    private func clipPathsOfOtherProjects() throws -> (paths: [URL], projectCount: Int) {
        guard let projectFolderURL else { return ([], 0) }
        let currentPath = currentProjectURL?.standardizedFileURL.path
        let projectFiles = try FileManager.default.contentsOfDirectory(
            at: projectFolderURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        .filter { $0.pathExtension.lowercased() == "mydaw" && $0.standardizedFileURL.path != currentPath }

        var paths: [URL] = []
        for url in projectFiles {
            do {
                let document = try JSONDecoder().decode(ProjectDocument.self, from: Data(contentsOf: url))
                for track in document.tracks {
                    paths += track.clips.flatMap { [$0.filePath] + ($0.tempo?.recordingPaths ?? []) }
                        .map { resolveClipURL($0, relativeTo: projectFolderURL) }
                }
            } catch {
                throw OtherProjectReadError(fileName: url.lastPathComponent, reason: error.localizedDescription)
            }
        }
        return (paths, projectFiles.count)
    }

    private func presentUnusedRecordingsResult(
        moved: [String],
        failed: [String],
        unusedURL: URL,
        clearedHistory: Bool,
        otherProjectCount: Int
    ) {
        let alert = NSAlert()
        alert.alertStyle = failed.isEmpty ? .informational : .warning
        if moved.isEmpty && failed.isEmpty {
            alert.messageText = String(localized: "No unused recordings")
            alert.informativeText = otherProjectCount > 0
                ? String(localized: "Every WAV file in the Recordings folder is used by this project or by the other projects in the same folder (\(otherProjectCount)).")
                : String(localized: "Every WAV file in the Recordings folder is used by the project.")
        } else {
            alert.messageText = String(localized: "Moved \(moved.count) unused recordings")
            alert.informativeText = String(localized: "These files are not used by the project and were moved to:\n\(unusedURL.path)")
            var lines = moved
            if otherProjectCount > 0 {
                lines += ["", String(localized: "Files used by the other projects in the same folder (\(otherProjectCount)) were left in place.")]
            }
            if clearedHistory {
                lines += ["", String(localized: "The Undo history was cleared, since it referred to moved files.")]
            }
            if !failed.isEmpty {
                lines += ["", String(localized: "Could not be moved:")] + failed
            }
            alert.accessoryView = listAccessoryView(lines)
        }
        alert.addButton(withTitle: String(localized: "OK"))
        alert.runModal()
    }

    /// A scrolling list of file names for an alert.
    private func listAccessoryView(_ lines: [String]) -> NSView {
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 420, height: 180))
        textView.string = lines.joined(separator: "\n")
        textView.isEditable = false
        textView.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        textView.textContainerInset = NSSize(width: 4, height: 4)
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 180))
        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        return scrollView
    }

    /// Shows `message` from the run loop: an alert opened from a main actor
    /// task would hold back every other such task until it is closed.
    func presentLater(_ message: String) {
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            onMainThread { self?.presentProjectError(message) }
        }
    }

    func presentProjectError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = String(localized: "MyDAW Project")
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "OK"))
        alert.runModal()
    }

    private func scheduleWaveformRenderSync() {
        waveformRenderSyncTask?.cancel()
        waveformRenderSyncTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.previewCommitDelay)
            guard !Task.isCancelled else { return }
            self?.syncWaveformRender()
        }
    }

    /// Draws the waveforms at the current zoom and track height again.
    func syncWaveformRender() {
        waveformRenderSyncTask?.cancel()
        waveformRenderSyncTask = nil
        if waveformRenderPixelsPerSecond != pixelsPerSecond {
            waveformRenderPixelsPerSecond = pixelsPerSecond
        }
        if waveformRenderTrackHeightScale != trackHeightScale {
            waveformRenderTrackHeightScale = trackHeightScale
        }
        refreshDrawWindow(force: true)
    }

    /// Keeps `waveformDrawWindow` around the visible range (measured
    /// at the waveforms' zoom); with `force` it is centred again at once.
    func refreshDrawWindow(force: Bool = false) {
        let visible = Double(max(1.0, timelineViewportWidth) / max(0.001, waveformRenderPixelsPerSecond))
        let start = timelineScrollTime
        let end = start + visible
        let current = waveformDrawWindow.range
        let margin = visible * 0.5
        if !force && start - margin >= current.lowerBound && end + margin <= current.upperBound { return }
        waveformDrawWindow.set((start - 2.0 * visible)...(end + 2.0 * visible))
    }

    // Zoom helpers
    public func zoomIn() {
        setPixelsPerSecond(pixelsPerSecond * 1.25)
    }

    public func zoomOut() {
        setPixelsPerSecond(pixelsPerSecond / 1.25)
    }

    /// Zooms horizontally while keeping the timeline position under
    /// `anchorOffset` (points from the left edge of the visible timeline) fixed.
    public func setPixelsPerSecond(_ newValue: CGFloat, anchorOffset: CGFloat) {
        let clampedValue = min(max(newValue, Self.minimumPixelsPerSecond), Self.maximumPixelsPerSecond)
        guard clampedValue != pixelsPerSecond else { return }

        let anchorTime = timelineScrollTime + Double(anchorOffset / pixelsPerSecond)
        pixelsPerSecond = clampedValue
        setScrollTimeAfterZoom(max(0.0, anchorTime - Double(anchorOffset / clampedValue)))
    }

    /// After a zoom the tracks must scroll even when the scroll time stays
    /// the same: the same time is now a different offset in points.
    private func setScrollTimeAfterZoom(_ time: Double) {
        if timelineScrollTime != time {
            timelineScrollTime = time
        } else {
            refreshDrawWindow()
            timelineScroll.onChange?(time)
        }
    }

    public func setPixelsPerSecond(_ newValue: CGFloat) {
        let clampedValue = min(max(newValue, Self.minimumPixelsPerSecond), Self.maximumPixelsPerSecond)
        guard clampedValue != pixelsPerSecond else { return }

        let cursorOffsetPixels = max(0.0, audioEngine.currentTime - timelineScrollTime) * Double(pixelsPerSecond)
        pixelsPerSecond = clampedValue
        setScrollTimeAfterZoom(max(
            0.0,
            audioEngine.currentTime - cursorOffsetPixels / Double(clampedValue)
        ))
    }

    public func snappedTimelineTime(_ time: Double) -> Double {
        let clampedTime = max(0.0, time)
        guard snapToGrid else { return clampedTime }
        SnapIndicator.shared.noteSnap()
        let map = tempoMap
        return map.seconds(atTick: map.nearestBeat(toTick: map.ticks(atSeconds: clampedTime)))
    }
}

/// The timeline's scroll position in seconds (see `timelineScroll`).
@MainActor
public final class TimelineScrollPosition: ObservableObject {
    @Published public var time: Double = 0.0
    /// Where the tracks' scroll view really is (points), reported on every
    /// scroll step. The ruler is placed by it, so the ruler and the tracks
    /// stay together even while a zoom has the tracks' scroll clamped short
    /// of `time` for a moment. Nil until the scroll view reports.
    @Published public var trackOffset: CGFloat?

    /// Set by the arranger: scrolls the tracks to follow a change at once.
    public var onChange: ((Double) -> Void)?
}

/// A view-only stretch shown while a scale control moves (see
/// `ProjectState.waveformScalePreview`). Only the stretching views observe it.
@MainActor
public final class PreviewScale: ObservableObject {
    /// Previewed value over the current one.
    @Published public private(set) var scale: CGFloat = 1.0
    /// The value to set when the control stops; nil when not previewing.
    public private(set) var target: CGFloat?
    /// Never previews: for views outside the arranger.
    public static let none = PreviewScale()

    func show(target: CGFloat, scale: CGFloat) {
        self.target = target
        if scale != self.scale { self.scale = scale }
    }

    func clear() {
        target = nil
        if scale != 1.0 { scale = 1.0 }
    }
}

/// Zoom and track-height scale (see `ProjectState.timelineGeometry`).
@MainActor
public final class TimelineGeometry: ObservableObject {
    @Published public internal(set) var pixelsPerSecond: CGFloat = 80.0
    @Published public internal(set) var trackHeightScale: CGFloat = 1.0
}

/// The timeline seconds waveforms are drawn for: the visible range and two
/// screens either side (see `ProjectState.refreshDrawWindow`). It moves only
/// when the view nears its edge or the waveforms' zoom changes, so scrolling
/// rarely redraws the waveforms, and a redraw draws a few screens, not the
/// whole song. Clips outside it are not built at all.
@MainActor
public final class DrawWindowState: ObservableObject {
    @Published public private(set) var range: ClosedRange<Double> =
        -Double.greatestFiniteMagnitude...Double.greatestFiniteMagnitude
    /// Draws everything: for waveforms outside the arranger.
    public static let unbounded = DrawWindowState()

    func set(_ window: ClosedRange<Double>) {
        if window != range { range = window }
    }
}

/// The modal panel shown while "Optimize Recordings" writes its files.
@MainActor
private final class RecordingOptimizeProgress: NSObject {
    let panel: NSPanel
    var onCancel: (() -> Void)?
    var error: Error?
    private let bar = NSProgressIndicator()
    private let label: NSTextField
    private let total: Int

    init(total: Int) {
        self.total = total
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 110),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        label = NSTextField(labelWithString: "")
        super.init()
        panel.title = String(localized: "Optimizing Recordings")
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = Double(max(1, total))
        let cancelButton = NSButton(title: String(localized: "Cancel"), target: self, action: #selector(cancel))
        cancelButton.keyEquivalent = "\u{1b}"
        let stack = NSStackView(views: [label, bar, cancelButton])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView = stack
        bar.widthAnchor.constraint(equalToConstant: 340).isActive = true
        cancelButton.trailingAnchor.constraint(equalTo: bar.trailingAnchor).isActive = true
        update(done: 0)
        panel.center()
    }

    func update(done: Int) {
        bar.doubleValue = Double(done)
        label.stringValue = String(localized: "Creating recording files… (\(done) / \(total))")
    }

    @objc private func cancel() {
        onCancel?()
    }
}

/// The current track and the mixer channels ⇧/⌘-clicked to be operated with
/// it. Observed only by the views that show them (track headers, mixer
/// strips); see `ProjectState.trackSelection`.
@MainActor
public final class TrackSelection: ObservableObject {
    @Published public internal(set) var currentTrackID: UUID?
    @Published public internal(set) var mixerGroupTrackIDs: Set<UUID> = []
}
