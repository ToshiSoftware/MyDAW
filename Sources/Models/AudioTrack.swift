import Foundation
import SwiftUI
import AVFoundation
import Combine

/// Linear gain limits shared by every mixer fader and send.
public enum MixerGain {
    public static let unity: Float = 1.0
    public static let maximum: Float = Float(pow(10.0, 6.0 / 20.0)) // +6 dB
}

public enum ChannelMode: String, CaseIterable, Identifiable, Codable {
    case mono = "Mono"
    case stereo = "Stereo"

    public var id: String { rawValue }
    public var channelCount: AVAudioChannelCount {
        switch self {
        case .mono: return 1
        case .stereo: return 2
        }
    }
}

/// What a track plays: recorded audio clips, or MIDI clips through an
/// instrument plug-in.
public enum TrackKind: String, Codable, Sendable {
    case audio
    case instrument
    /// One output bus of an instrument track's plug-in, as its own channel
    /// (see ProjectState+InstrumentOutputs).
    case instrumentOutput
    /// A mixer channel that other channels send to (see ProjectState+OutputRouting).
    case bus
    /// One take of an audio track: clips only, no mixer channel of its own
    /// (see ProjectState+Takes).
    case take

    /// Its row belongs right below the track `parentTrackID`.
    public var isChild: Bool { self == .instrumentOutput || self == .take }
    /// Whether the track's lane takes audio clips.
    public var holdsAudioClips: Bool { self == .audio || self == .take }
    /// Shown in the mixer only, not in the arranger.
    public var isMixerOnly: Bool { self == .instrumentOutput || self == .bus }
}

@MainActor
public final class AudioTrack: Identifiable, ObservableObject {
    public let id: UUID
    public let kind: TrackKind
    /// `.instrumentOutput` only: the instrument track and which of its
    /// plug-in's output buses (1 and up). `.take`: the audio track, and the
    /// take's number (see `takeNumber`).
    public let parentTrackID: UUID?
    public let outputBus: Int
    /// `.take` only: 1...99. Kept in `outputBus`, which MyDAW 5.1 and earlier
    /// save back as it was, so a take is still one after a visit there.
    public var takeNumber: Int { outputBus }
    /// An audio track in take mode: it has takes (kept in step with the rows
    /// by `ProjectState.rowsDidChange`).
    @Published public internal(set) var hasTakes = false
    /// Its takes' rows are shown in the arranger.
    @Published public internal(set) var areTakesShown = false
    /// The take whose R is on: recording on this track goes to it. The
    /// track's own `isRecordArmed` is on along with it, so input, monitoring
    /// and capture work as on any armed track.
    @Published public private(set) var armedTake: AudioTrack?
    /// The take whose S is on: it plays instead of the track's clips.
    @Published public private(set) var soloedTake: AudioTrack?
    /// The clips this track plays.
    public var playedClips: [AudioClip] { soloedTake?.clips ?? clips }
    /// Where a recording on this track puts its clip.
    public var recordingTarget: AudioTrack { armedTake ?? self }

    /// Turns on R of `take` alone among this track's takes (nil: of none).
    func setArmedTake(_ take: AudioTrack?) {
        armedTake?.isRecordArmed = false
        armedTake = take
        take?.isRecordArmed = true
        isRecordArmed = take != nil
    }

    /// Turns on S of `take` alone among this track's takes (nil: of none).
    /// The track's own S has nothing to do with it.
    func setSoloedTake(_ take: AudioTrack?) {
        soloedTake?.isSoloed = false
        soloedTake = take
        take?.isSoloed = true
    }
    /// A take's colour and channel mode follow its track's.
    private weak var followedParent: AudioTrack?
    private var parentObservers: [AnyCancellable] = []
    /// The channel whose fader this channel's output goes to; nil: MASTER.
    @Published public var outputDestinationID: UUID?
    /// An instrument track: its output channels are hidden in the mixer
    /// (they keep sounding).
    @Published public var areOutputChannelsHidden = false
    @Published public var name: String
    @Published public var channelMode: ChannelMode
    @Published public var inputChannelIndex: Int // 0-indexed hardware channel offset
    @Published public var isRecordArmed: Bool    // Record mode vs Playback mode
    @Published public var isMuted: Bool
    @Published public var isSoloed: Bool
    /// The folder this track is in, if any.
    @Published public internal(set) var folderID: UUID?
    /// Set while the track's folder has its M / S on. These hold the track
    /// muted or soloed whatever its own buttons say, and its own state comes
    /// back when the folder's button is turned off.
    @Published public internal(set) var isMutedByFolder = false
    @Published public internal(set) var isSoloedByFolder = false
    /// Mute and solo as the audio follows them.
    public var effectiveMuted: Bool { isMuted || isMutedByFolder }
    public var effectiveSoloed: Bool { isSoloed || isSoloedByFolder }
    @Published public var isInputMonitoring: Bool // live input through the mixer while armed
    @Published public var volume: Float         // 0.0 ... MixerGain.maximum (1.0 = 0dB)
    @Published public var pan: Float            // -1.0 ... 1.0 (0.0 = Center)
    /// The [A] button: the blue line is shown and its gain applied. Off, the
    /// dots are kept but the track plays at 0 dB automation gain.
    @Published public var isVolumeAutomationEnabled = false
    /// The line's dots in time order. A gain apart from the fader.
    @Published public var volumeAutomation: [VolumeAutomationPoint] = []
    @Published public var trackHeight: CGFloat
    /// Height of a track nobody has resized.
    /// A plain constant, so default arguments (evaluated outside the main
    /// actor) can use it.
    public nonisolated static let defaultTrackHeight: CGFloat = 170.0
    /// Height of a take nobody has resized.
    public nonisolated static let defaultTakeHeight: CGFloat = 85.0
    public var defaultHeight: CGFloat { kind == .take ? Self.defaultTakeHeight : Self.defaultTrackHeight }
    @Published public var color: Color
    @Published public var audioFileURL: URL?
    @Published public private(set) var clips: [AudioClip] = [] {
        didSet { observeClips() }
    }
    // Overlap display of one clip depends on its neighbours, so any clip's
    // change must re-render the whole lane.
    private var clipObservers: [AnyCancellable] = []
    /// MIDI clips of an instrument track (always empty on an audio track).
    @Published public private(set) var midiClips: [MIDIClip] = [] {
        didSet { observeMIDIClips() }
    }
    private var midiClipObservers: [AnyCancellable] = []
    @Published public var selectedMIDIClipIDs: Set<UUID> = []
    /// The instrument plug-in of an instrument track (nil: none chosen yet).
    @Published public var instrument: TrackPluginDescriptor?
    /// Set by the engine while the instrument plug-in is being built.
    @Published public internal(set) var isInstrumentLoading = false
    /// Armed to record audio from the input. An armed instrument track
    /// takes the MIDI keyboard instead.
    public var isAudioRecordArmed: Bool { isRecordArmed && kind == .audio }
    @Published public var plugins: [TrackPluginDescriptor] = []
    @Published public var fxSends: [FXSend] = []
    @Published public var selectedClipIDs: Set<UUID> = []
    /// Meter levels, kept in their own object so their 30 Hz updates redraw
    /// only the meters and not every view that observes the track.
    public let meter = TrackMeter()
    public var currentInputPeak: Float { meter.inputPeak }
    public var currentOutputPeak: Float { meter.outputPeak.maximum }
    public var outputStereoPeak: StereoPeak { meter.outputPeak }

    public init(
        id: UUID = UUID(),
        kind: TrackKind = .audio,
        name: String,
        channelMode: ChannelMode = .stereo,
        inputChannelIndex: Int = 0,
        isRecordArmed: Bool = false,
        isMuted: Bool = false,
        isSoloed: Bool = false,
        isInputMonitoring: Bool = false,
        volume: Float = 1.0,
        pan: Float = 0.0,
        trackHeight: CGFloat = AudioTrack.defaultTrackHeight,
        color: Color = Color.cyan,
        audioFileURL: URL? = nil,
        instrument: TrackPluginDescriptor? = nil,
        plugins: [TrackPluginDescriptor] = [],
        fxSends: [FXSend] = [],
        parentTrackID: UUID? = nil,
        outputBus: Int = 0,
        outputDestinationID: UUID? = nil
    ) {
        self.outputDestinationID = outputDestinationID
        self.id = id
        self.kind = kind
        self.parentTrackID = parentTrackID
        self.outputBus = outputBus
        self.name = name
        self.channelMode = channelMode
        self.inputChannelIndex = inputChannelIndex
        self.isRecordArmed = isRecordArmed
        self.isMuted = isMuted
        self.isSoloed = isSoloed
        self.isInputMonitoring = isInputMonitoring
        self.volume = volume
        self.pan = pan
        self.trackHeight = max(1.0, trackHeight)
        self.color = color
        self.audioFileURL = audioFileURL
        self.instrument = instrument
        self.plugins = plugins
        self.fxSends = fxSends
        if let audioFileURL {
            let clip = AudioClip(startTime: 0.0, fileURL: audioFileURL)
            self.clips = [clip]
            clip.loadMetadata()
        }
        observeClips()
    }

    /// An empty take of `parent`.
    public convenience init(takeNumber: Int, of parent: AudioTrack) {
        self.init(
            kind: .take,
            name: Self.takeName(takeNumber),
            channelMode: parent.channelMode,
            trackHeight: Self.defaultTakeHeight,
            color: parent.color,
            parentTrackID: parent.id,
            outputBus: takeNumber
        )
    }

    /// "01" ... "99".
    public nonisolated static func takeName(_ number: Int) -> String {
        String(format: "%02d", number)
    }

    /// Keeps a take's colour and channel mode the same as its track's.
    func followParent(_ parent: AudioTrack) {
        guard followedParent !== parent else { return }
        followedParent = parent
        parentObservers = [
            parent.$color.sink { [weak self] color in
                if let self, self.color != color { self.color = color }
            },
            parent.$channelMode.sink { [weak self] mode in
                if let self, self.channelMode != mode { self.channelMode = mode }
            },
        ]
    }

    private func observeClips() {
        clipObservers = clips.map { clip in
            clip.objectWillChange.sink { [weak self] _ in
                self?.objectWillChange.send()
            }
        }
    }

    private func observeMIDIClips() {
        midiClipObservers = midiClips.map { clip in
            clip.objectWillChange.sink { [weak self] _ in
                self?.objectWillChange.send()
            }
        }
    }

    public func restoreMIDIClip(_ clip: MIDIClip) {
        midiClips.append(clip)
    }

    public func replaceMIDIClips(_ restoredClips: [MIDIClip]) {
        midiClips = restoredClips
        selectedMIDIClipIDs.formIntersection(midiClips.map(\.id))
    }

    /// Puts the MIDI clips in the layer order `ids` (bottom to top).
    public func reorderMIDIClips(_ ids: [UUID]) {
        let byID = Dictionary(midiClips.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let reordered = ids.compactMap { byID[$0] }
        guard reordered.count == midiClips.count else { return }
        replaceMIDIClips(reordered)
    }

    public func removeMIDIClip(id: UUID) {
        midiClips.removeAll { $0.id == id }
        selectedMIDIClipIDs.remove(id)
    }

    /// Inserts `clip` directly below (drawn under) the clip with `id`.
    public func insertMIDIClip(_ clip: MIDIClip, below id: UUID) {
        midiClips.insert(clip, at: midiClips.firstIndex(where: { $0.id == id }) ?? 0)
    }

    /// Inserts `clip` directly above (drawn over) the clip with `id`.
    public func insertMIDIClip(_ clip: MIDIClip, above id: UUID) {
        midiClips.insert(clip, at: midiClips.firstIndex(where: { $0.id == id }).map { $0 + 1 } ?? midiClips.count)
    }

    /// The first selected clip in layer order; setting it selects only that
    /// clip on this track.
    public var selectedClipId: UUID? {
        get { clips.first(where: { selectedClipIDs.contains($0.id) })?.id }
        set { selectedClipIDs = newValue.map { [$0] } ?? [] }
    }

    public var isRecordingMode: Bool {
        return isRecordArmed
    }

    public func addClip(startTime: Double, fileURL: URL, sampleRate: Double? = nil) -> AudioClip {
        let clip = AudioClip(startTime: startTime, fileURL: fileURL, sampleRate: sampleRate)
        clips.append(clip)
        audioFileURL = fileURL
        return clip
    }

    public func appendLivePeaks(_ points: [(min: Float, max: Float)]) {
        clips.last?.appendLivePeaks(points)
    }

    public func appendLiveChannelPeaks(_ channelPoints: [[(min: Float, max: Float)]]) {
        clips.last?.appendLiveChannelPeaks(channelPoints)
    }

    public func moveClip(id: UUID, to startTime: Double) {
        clips.first(where: { $0.id == id })?.startTime = max(0.0, startTime)
    }

    @discardableResult
    public func removeClipForTransfer(id: UUID) -> AudioClip? {
        guard let index = clips.firstIndex(where: { $0.id == id }) else { return nil }
        let clip = clips.remove(at: index)
        selectedClipIDs.remove(id)
        audioFileURL = clips.last?.fileURL
        return clip
    }

    public func deleteClip(id: UUID, removeFile: Bool = true) {
        guard let index = clips.firstIndex(where: { $0.id == id }) else { return }
        let clip = clips.remove(at: index)
        let fileIsStillReferenced = clips.contains { $0.fileURL == clip.fileURL }
        if removeFile && !fileIsStillReferenced {
            try? FileManager.default.removeItem(at: clip.fileURL)
        }
        selectedClipIDs.remove(id)
        audioFileURL = clips.last?.fileURL
    }

    public func duplicateClip(id: UUID) -> AudioClip? {
        guard let source = clips.first(where: { $0.id == id }) else { return nil }
        let copy = source.duplicate(at: source.startTime + source.duration)
        clips.append(copy)
        selectedClipId = copy.id
        return copy
    }

    public func splitClip(id: UUID, at timelineTime: Double) -> Bool {
        guard let index = clips.firstIndex(where: { $0.id == id }) else { return false }
        let source = clips[index]
        let splitOffset = timelineTime - source.startTime
        guard splitOffset >= AudioClip.minimumDuration,
              splitOffset <= source.duration - AudioClip.minimumDuration else { return false }
        let originalFadeOutDuration = source.fadeOutDuration

        let rightClip = AudioClip(
            startTime: timelineTime,
            fileURL: source.fileURL
        )
        rightClip.loadMetadata()
        rightClip.setTrim(
            startTime: timelineTime,
            sourceStartTime: source.sourceStartTime + splitOffset,
            duration: source.duration - splitOffset
        )
        rightClip.setGainDB(source.gainDB)
        rightClip.setFadeOutDuration(originalFadeOutDuration)
        rightClip.fadeOutCurve = source.fadeOutCurve
        rightClip.sourceTakeNumber = source.sourceTakeNumber
        rightClip.tempo = source.tempo
        source.setTrim(
            startTime: source.startTime,
            sourceStartTime: source.sourceStartTime,
            duration: splitOffset
        )
        source.setFadeOutDuration(0.0)
        clips.insert(rightClip, at: index + 1)
        selectedClipId = rightClip.id
        return true
    }

    public func insertPlugin(_ descriptor: TrackPluginDescriptor) {
        if plugins.contains(where: { $0.id == descriptor.id }) {
            if let index = plugins.firstIndex(where: { $0.id == descriptor.id }) {
                plugins[index].enabled = true
            }
            return
        }
        plugins.append(descriptor)
    }

    public func removePlugin(id: UUID) {
        plugins.removeAll { $0.id == id }
    }

    public func movePlugin(id: UUID, before targetID: UUID) {
        guard id != targetID,
              let sourceIndex = plugins.firstIndex(where: { $0.id == id }),
              let targetIndex = plugins.firstIndex(where: { $0.id == targetID }) else { return }
        let plugin = plugins.remove(at: sourceIndex)
        let adjustedTargetIndex = targetIndex > sourceIndex ? targetIndex - 1 : targetIndex
        plugins.insert(plugin, at: adjustedTargetIndex)
    }

    public func restoreClip(_ clip: AudioClip) {
        clips.append(clip)
    }

    /// Inserts `clip` directly below the clip with `id` in layer order
    /// (on top of everything when `id` is not found).
    public func insertClip(_ clip: AudioClip, below id: UUID) {
        let index = clips.firstIndex(where: { $0.id == id }) ?? clips.count
        clips.insert(clip, at: index)
    }

    /// Puts the clips in the layer order `ids` (bottom to top).
    public func reorderClips(_ ids: [UUID]) {
        let byID = Dictionary(clips.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let reordered = ids.compactMap { byID[$0] }
        guard reordered.count == clips.count else { return }
        replaceClips(reordered)
    }

    public func replaceClips(_ restoredClips: [AudioClip]) {
        clips = restoredClips
        audioFileURL = clips.last?.fileURL
        selectedClipIDs.formIntersection(clips.map(\.id))
    }

    /// Replaces the clip with `id` by `pieces`, at its place in layer order.
    public func replaceClip(id: UUID, with pieces: [AudioClip]) {
        guard let index = clips.firstIndex(where: { $0.id == id }) else { return }
        var rebuilt = clips
        rebuilt.replaceSubrange(index...index, with: pieces)
        replaceClips(rebuilt)
    }

    /// Copies of the audio between two timeline times, in layer order.
    public func clipPieces(from start: Double, to end: Double) -> [AudioClip] {
        clips.compactMap { $0.piece(from: start, to: end) }
    }

    /// Removes the audio between two timeline times, cutting clips that
    /// straddle the edges. Returns true when anything changed.
    @discardableResult
    public func removeAudio(from start: Double, to end: Double) -> Bool {
        rebuildClips { clip, clipEnd in
            [clip.piece(from: clip.startTime, to: start), clip.piece(from: end, to: clipEnd)].compactMap { $0 }
        } overlapping: { clip, clipEnd in
            clip.startTime < end && clipEnd > start
        }
    }

    /// Keeps only the audio between two timeline times.
    @discardableResult
    public func cropAudio(from start: Double, to end: Double) -> Bool {
        rebuildClips { clip, _ in
            [clip.piece(from: start, to: end)].compactMap { $0 }
        } overlapping: { clip, clipEnd in
            clip.startTime < start || clipEnd > end
        }
    }

    /// Splits every clip that spans any of `times`.
    @discardableResult
    public func splitAudio(at times: [Double]) -> Bool {
        func cuts(_ clip: AudioClip, _ clipEnd: Double) -> [Double] {
            // Every piece must be long enough to be a clip: one that is not
            // would be lost.
            let shortest = AudioClip.minimumDuration - 1e-9
            return times.sorted().reduce(into: []) { cuts, time in
                if time - (cuts.last ?? clip.startTime) >= shortest, clipEnd - time >= shortest { cuts.append(time) }
            }
        }
        return rebuildClips { clip, clipEnd in
            let edges = [clip.startTime] + cuts(clip, clipEnd) + [clipEnd]
            return zip(edges, edges.dropFirst()).compactMap { clip.piece(from: $0, to: $1) }
        } overlapping: { clip, clipEnd in
            !cuts(clip, clipEnd).isEmpty
        }
    }

    /// Replaces each clip matching `overlapping` with `pieces` of it, keeping
    /// layer order. Returns true when any clip was replaced.
    private func rebuildClips(
        _ pieces: (AudioClip, Double) -> [AudioClip],
        overlapping: (AudioClip, Double) -> Bool
    ) -> Bool {
        var changed = false
        var rebuilt: [AudioClip] = []
        for clip in clips {
            let clipEnd = clip.startTime + clip.duration
            if overlapping(clip, clipEnd) {
                changed = true
                rebuilt.append(contentsOf: pieces(clip, clipEnd))
            } else {
                rebuilt.append(clip)
            }
        }
        guard changed else { return false }
        replaceClips(rebuilt)
        return true
    }
}

/// A track's input and output meter levels.
@MainActor
public final class TrackMeter: ObservableObject {
    @Published public private(set) var inputPeak: Float = 0.0
    @Published public private(set) var outputPeak: StereoPeak = .zero

    /// Publishes only what changed, so idle meters cause no redraws. Levels
    /// below -100 dB drop to exactly zero.
    public func update(inputPeak newInput: Float, outputPeak newOutput: StereoPeak) {
        let input = newInput < 1e-5 ? 0 : newInput
        if input != inputPeak { inputPeak = input }
        if newOutput != outputPeak { outputPeak = newOutput }
    }
}
