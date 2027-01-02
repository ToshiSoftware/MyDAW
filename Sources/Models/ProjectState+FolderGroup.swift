import Foundation
import AppKit

// MARK: - Group folders

/// A group folder's audio tracks (the microphones of a drum kit, say) are
/// meant to be edited, recorded and comped as one (docs/FOLDER_GROUP_PLAN_en.md).
/// They always have the same set of takes, so a take has a counterpart with
/// its number on each of them. Clips carry no mark: counterparts are found by
/// their place. Instrument tracks may be in the folder but are not part of
/// the group.
/// Where a copied clip was in a group folder.
struct ClipboardGroupPlace {
    let folderID: UUID
    /// The audio track (for a clip in a take, the take's).
    let trackID: UUID
    /// Nil: on the track itself.
    let takeNumber: Int?
}

/// A drag of one of a clip's handles, applied to every clip that goes with
/// it. Each step starts from the values at the beginning, so clips stopped at
/// a limit on the way keep their differences.
@MainActor
struct ClipHandleEdit {
    private struct Member {
        let clip: AudioClip
        let start: Double
        let sourceStart: Double
        let duration: Double
        let gainDB: Double

        @MainActor
        init(_ clip: AudioClip) {
            self.clip = clip
            start = clip.startTime
            sourceStart = clip.sourceStartTime
            duration = clip.duration
            gainDB = clip.gainDB
        }
    }

    var clipIDs: Set<UUID> { Set((members + neighbours).map(\.clip.id)) }

    /// The dragged clip first.
    private let members: [Member]
    /// The clips joined to the dragged edge: their adjoining edge goes along.
    private let neighbours: [Member]
    var hasNeighbours: Bool { !neighbours.isEmpty }

    init(_ clips: [AudioClip], neighbours: [AudioClip] = []) {
        members = clips.map(Member.init)
        self.neighbours = neighbours.map(Member.init)
    }

    func setFade(atStart: Bool, _ duration: Double) {
        for member in members {
            if atStart {
                member.clip.setFadeInDuration(duration)
            } else {
                member.clip.setFadeOutDuration(duration)
            }
        }
    }

    func setCurve(atStart: Bool, _ curve: FadeCurve) {
        for member in members {
            if atStart {
                member.clip.fadeInCurve = curve
            } else {
                member.clip.fadeOutCurve = curve
            }
        }
    }

    /// The dragged clip's gain; the others change by the same number of dB.
    /// One at -∞ stays there unless the dragged clip began at -∞ too.
    func setGain(_ gainDB: Double) {
        guard let dragged = members.first else { return }
        let floor = AudioClip.silenceGainDB
        dragged.clip.setGainDB(gainDB)
        let delta = max(floor, min(AudioClip.maximumGainDB, gainDB)) - max(floor, dragged.gainDB)
        for member in members.dropFirst() where member.gainDB.isFinite || !dragged.gainDB.isFinite {
            member.clip.setGainDB(max(floor, member.gainDB) + delta)
        }
    }

    /// Moves the start edges to `time`: no further than the first sample any
    /// of the files has, nor closer than the shortest clip to an end.
    func trimStart(to time: Double) {
        guard let dragged = members.first else { return }
        let limits = Self.startLimits(members).clamped(to: Self.endLimits(neighbours))
        let delta = min(limits.upperBound, max(limits.lowerBound, time - dragged.start))
        Self.moveStarts(of: members, by: delta)
        Self.moveEnds(of: neighbours, by: delta)
    }

    /// Moves the end edges to `time`: no further than the last sample any of
    /// the files has, nor closer than the shortest clip to a start.
    func trimEnd(to time: Double) {
        guard let dragged = members.first else { return }
        let limits = Self.endLimits(members).clamped(to: Self.startLimits(neighbours))
        let delta = min(limits.upperBound, max(limits.lowerBound, time - dragged.start - dragged.duration))
        Self.moveEnds(of: members, by: delta)
        Self.moveStarts(of: neighbours, by: delta)
    }

    // How far the edges of all the clips can move, always including 0.

    private static func startLimits(_ members: [Member]) -> ClosedRange<Double> {
        let lower = members.map { -$0.sourceStart }.max() ?? -.infinity
        let upper = members.map { $0.duration - AudioClip.minimumDuration }.min() ?? .infinity
        return min(0, lower)...max(0, upper)
    }

    private static func endLimits(_ members: [Member]) -> ClosedRange<Double> {
        let lower = members.map { AudioClip.minimumDuration - $0.duration }.max() ?? -.infinity
        // A missing file's length is not known.
        let upper = members.map {
            $0.clip.originalDuration > 0 ? $0.clip.originalDuration - $0.sourceStart - $0.duration : .infinity
        }.min() ?? .infinity
        return min(0, lower)...max(0, upper)
    }

    private static func moveStarts(of members: [Member], by delta: Double) {
        for member in members {
            member.clip.setTrim(
                startTime: member.start + delta,
                sourceStartTime: member.sourceStart + delta,
                duration: member.duration - delta
            )
        }
    }

    private static func moveEnds(of members: [Member], by delta: Double) {
        for member in members {
            member.clip.setTrim(
                startTime: member.start, sourceStartTime: member.sourceStart, duration: member.duration + delta)
        }
    }
}

extension ProjectState {
    /// Clips whose edges are at most this far apart (in seconds) go together.
    static let groupClipTolerance = 0.001
    /// How far clips recorded together may differ (in seconds) and still be
    /// cut to the same length.
    static let recordedClipTolerance = 0.5

    /// The audio tracks of a folder, without their takes.
    func audioTracks(in folder: TrackFolder) -> [AudioTrack] {
        tracks(in: folder).filter { $0.kind == .audio }
    }

    /// The group folder an audio track or a take is in, if any.
    func groupFolder(of track: AudioTrack) -> TrackFolder? {
        guard track.kind.holdsAudioClips,
              let folder = folder(withID: track.folderID), folder.isGroup else { return nil }
        return folder
    }

    /// The numbers of a track's takes.
    func takeNumbers(of track: AudioTrack) -> [Int] {
        takes(of: track).map(\.takeNumber)
    }

    /// The take numbers every audio track of the group has.
    private func groupTakeNumbers(of folder: TrackFolder) -> [Int] {
        audioTracks(in: folder).first.map(takeNumbers(of:)) ?? []
    }

    // MARK: Turning a group on and off

    /// The tracks that keep the folder from becoming a group.
    func tracksWithTakes(in folder: TrackFolder) -> [AudioTrack] {
        audioTracks(in: folder).filter(\.hasTakes)
    }

    /// Turns the group on or off, only while stopped. It goes on only when
    /// no track in the folder has takes. Returns false when refused.
    @discardableResult
    func setGroup(_ isGroup: Bool, for folder: TrackFolder) -> Bool {
        guard folder.isGroup != isGroup else { return true }
        guard canChangeTakes, !isGroup || tracksWithTakes(in: folder).isEmpty else { return false }
        folder.isGroup = isGroup
        if isGroup {
            // R and I are the same on all tracks; where they differ, off.
            let lanes = audioTracks(in: folder)
            if Set(lanes.map(\.isRecordArmed)).count > 1 { lanes.forEach { $0.isRecordArmed = false } }
            if Set(lanes.map(\.isInputMonitoring)).count > 1 { lanes.forEach { $0.isInputMonitoring = false } }
            audioEngine.syncTracks(tracks, fxChannels: fxChannels)
        }
        return true
    }

    /// Whether the clips of the tracks that have any lie at the same places.
    func areClipsAligned(_ tracks: [AudioTrack]) -> Bool {
        Self.areAligned(tracks.map(\.clips).filter { !$0.isEmpty })
    }

    private static func areAligned(_ lanes: [[AudioClip]]) -> Bool {
        let layouts = lanes.map { clips in
            clips.map { (start: $0.startTime, end: $0.startTime + $0.duration) }
                .sorted { ($0.start, $0.end) < ($1.start, $1.end) }
        }
        guard let first = layouts.first else { return true }
        return layouts.dropFirst().allSatisfy { layout in
            layout.count == first.count && zip(layout, first).allSatisfy {
                abs($0.start - $1.start) <= groupClipTolerance && abs($0.end - $1.end) <= groupClipTolerance
            }
        }
    }

    /// The folder's G button: explains why the group cannot be turned on, and
    /// asks before turning off one that could not be turned on again.
    public func confirmToggleGroup(_ folder: TrackFolder) {
        guard canChangeTakes else { return }
        if folder.isGroup {
            guard tracksWithTakes(in: folder).isEmpty || askToContinue(
                String(localized: "Turn off the group “\(folder.name)”?"),
                detail: Self.noReturnDetail,
                button: String(localized: "Turn Off")
            ) else { return }
            setGroup(false, for: folder)
            return
        }
        let withTakes = tracksWithTakes(in: folder)
        guard withTakes.isEmpty else {
            let names = withTakes.map(\.name).joined(separator: "\n")
            showGroupMessage(
                String(localized: "“\(folder.name)” cannot become a group."),
                detail: String(localized: "These tracks have takes:\n\(names)\n\nA group is made from tracks without takes. “Duplicate Track Without Takes” in a track's right-click menu, or “Duplicate Folder Without Takes” in the folder's, makes such copies.")
            )
            return
        }
        if !areClipsAligned(audioTracks(in: folder)) {
            guard askToContinue(
                String(localized: "The clips in “\(folder.name)” do not start and end together."),
                detail: String(localized: "They are filled with silence up to the length of the longest clip, so that every track has clips of the same length. The new clips are made as new files; the recordings are not changed. Undo brings the original clips back."),
                button: String(localized: "Align and Make Group")
            ) else { return }
            do {
                try alignClips(in: folder)
            } catch {
                showGroupMessage(
                    String(localized: "The clips could not be aligned, so the group was not made."),
                    detail: error.localizedDescription)
                return
            }
        }
        setGroup(true, for: folder)
    }

    /// Makes every clip in the folder start and end together with clips on
    /// the other tracks, as one undo step. Where the clips of all tracks that
    /// overlap in time do not match, each track gets one clip from the first
    /// start to the last end among them, with silence where it had nothing.
    /// Tracks without any clip stay empty. On an error nothing is changed.
    func alignClips(in folder: TrackFolder) throws {
        let lanes = audioTracks(in: folder).filter { !$0.clips.isEmpty }
        var newClips: [(track: AudioTrack, old: Set<UUID>, new: AudioClip)] = []
        var madeFiles: [URL] = []
        do {
            for span in Self.overlappingSpans(of: lanes.flatMap(\.clips)) {
                let parts = lanes.map { lane in
                    lane.clips.filter { $0.startTime < span.upperBound && $0.startTime + $0.duration > span.lowerBound
                        && $0.startTime >= span.lowerBound - Self.groupClipTolerance / 2
                        && $0.startTime + $0.duration <= span.upperBound + Self.groupClipTolerance / 2 }
                }
                guard !Self.areAligned(parts) else { continue }
                for (lane, clips) in zip(lanes, parts) {
                    let clip = try filledClip(from: clips, on: lane, span: span)
                    if !clips.contains(where: { $0.fileURL == clip.fileURL }) { madeFiles.append(clip.fileURL) }
                    newClips.append((lane, Set(clips.map(\.id)), clip))
                }
            }
        } catch {
            madeFiles.forEach { try? FileManager.default.removeItem(at: $0) }
            throw error
        }
        beginClipEdit()
        for (track, old, new) in newClips {
            track.replaceClips(track.clips.filter { !old.contains($0.id) } + [new])
        }
        endClipEdit()
        audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
    }

    /// The stretches of time covered by clips that overlap one another.
    /// Clips that only touch (after a split) are in separate ones.
    static func overlappingSpans(of clips: [AudioClip]) -> [Range<Double>] {
        var spans: [Range<Double>] = []
        for clip in clips.sorted(by: { $0.startTime < $1.startTime }) {
            let end = clip.startTime + clip.duration
            if let last = spans.last, clip.startTime < last.upperBound - groupClipTolerance {
                spans[spans.count - 1] = last.lowerBound..<max(last.upperBound, end)
            } else {
                spans.append(clip.startTime..<end)
            }
        }
        return spans
    }

    /// One clip over `span` that sounds as `clips` of `track` do. A clip on
    /// its own keeps its gain and mute as settings of the new one.
    private func filledClip(from clips: [AudioClip], on track: AudioTrack, span: Range<Double>) throws -> AudioClip {
        let source = AudioTrack(name: track.name, channelMode: track.channelMode)
        source.replaceClips(clips.map { $0.duplicate(at: $0.startTime) })
        // Muted clips are left out of the sound, unless there are no others.
        let isMuted = !clips.isEmpty && clips.allSatisfy(\.isMuted)
        if isMuted { source.clips.forEach { $0.isMuted = false } }
        let single = clips.count == 1 ? clips[0] : nil
        if single != nil { source.clips[0].setGainDB(0) }
        let clip = try Self.makeClip(
            from: source, start: span.lowerBound, end: span.upperBound,
            rate: audioEngine.hardwareSampleRate,
            directory: audioEngine.recordingsDirectory,
            name: track.name, prefix: "Align_"
        )
        if let single { clip.setGainDB(single.gainDB) }
        clip.isMuted = isMuted
        clip.sourceTakeNumber = single?.sourceTakeNumber
        return clip
    }

    /// Shown before anything after which tracks with takes are out of a group.
    static var noReturnDetail: String {
        String(localized: "The tracks and their takes stay, but tracks with takes cannot be put in a group again.")
    }

    // MARK: Moving tracks in and out

    enum GroupMoveRefusal {
        /// A track with takes cannot join a group.
        case hasTakes
        /// Joining a group with takes makes rows, so only while stopped.
        case notStopped
    }

    /// Why `track` cannot be moved to `folderID`; nil when it can.
    func groupMoveRefusal(of track: AudioTrack, to folderID: UUID?) -> GroupMoveRefusal? {
        guard track.kind == .audio, track.folderID != folderID,
              let folder = folder(withID: folderID), folder.isGroup else { return nil }
        if track.hasTakes { return .hasTakes }
        if !groupTakeNumbers(of: folder).isEmpty && !canChangeTakes { return .notStopped }
        return nil
    }

    enum GroupMoveQuestion {
        /// The track has takes and could not be put back.
        case leavesWithTakes
        /// The track gets the group's takes, for good.
        case getsTakes(TrackFolder)
    }

    /// What to ask about before `track` is moved to `folderID`, if anything.
    func groupMoveQuestion(of track: AudioTrack, to folderID: UUID?) -> GroupMoveQuestion? {
        guard track.kind == .audio, track.folderID != folderID else { return nil }
        if track.hasTakes, groupFolder(of: track) != nil { return .leavesWithTakes }
        if let folder = folder(withID: folderID), folder.isGroup, !groupTakeNumbers(of: folder).isEmpty {
            return .getsTakes(folder)
        }
        return nil
    }

    /// Before a track is dropped somewhere: says why it cannot go there, or
    /// asks about what could not be taken back. False: leave it where it is.
    public func confirmMove(of track: AudioTrack, to folderID: UUID?) -> Bool {
        guard track.kind == .audio, track.folderID != folderID else { return true }
        switch groupMoveRefusal(of: track, to: folderID) {
        case .hasTakes:
            showGroupMessage(
                String(localized: "“\(track.name)” cannot be put in the group."),
                detail: String(localized: "The track has takes. “Duplicate Track Without Takes” in its right-click menu makes a copy that can be put in.")
            )
            return false
        case .notStopped:
            showGroupMessage(
                String(localized: "“\(track.name)” cannot be put in the group."),
                detail: String(localized: "Stop playback or recording first.")
            )
            return false
        case nil:
            break
        }
        switch groupMoveQuestion(of: track, to: folderID) {
        case .leavesWithTakes:
            return askToContinue(
                String(localized: "Take “\(track.name)” out of the group?"),
                detail: Self.noReturnDetail,
                button: String(localized: "Take Out")
            )
        case .getsTakes(let folder):
            return askToContinue(
                String(localized: "Put “\(track.name)” in the group “\(folder.name)”?"),
                detail: String(localized: "The track gets the same takes as the group's other tracks, empty. Its clips stay on the track. Take mode cannot be turned off again."),
                button: String(localized: "Put In")
            )
        case nil:
            return true
        }
    }

    /// An audio track that has just come into a group (moved or new) gets the
    /// R and I of the group's other tracks, and empty takes with the numbers
    /// they have.
    func matchToGroup(_ track: AudioTrack) {
        guard track.kind == .audio, !track.hasTakes, let folder = groupFolder(of: track),
              let other = audioTracks(in: folder).first(where: { $0 !== track }) else { return }
        // What is recorded is fixed while recording.
        let isLocked = audioEngine.isRecordingLocked
        track.isInputMonitoring = other.isInputMonitoring
        if other.hasTakes {
            track.areTakesShown = other.areTakesShown
            insertTakes(takeNumbers(of: other).map { AudioTrack(takeNumber: $0, of: track) }, of: track)
            // Recording goes to a take from now on.
            let armed = isLocked ? nil : other.armedTake?.takeNumber
            track.setArmedTake(armed.flatMap { number in takes(of: track).first { $0.takeNumber == number } })
        } else if !isLocked {
            track.isRecordArmed = other.isRecordArmed
        }
        applyFolderStates()
        audioEngine.syncTracks(tracks, fxChannels: fxChannels)
    }

    // MARK: Recording

    /// Clips recorded together on a group's tracks end together even if
    /// their files differ by a few samples: all are cut to what they share. A
    /// clip that differs by more (its file could not be written) is left.
    func matchRecordedClips(_ recorded: [UUID: AudioClip]) {
        for folder in folders where folder.isGroup {
            let clips = audioTracks(in: folder).compactMap { track in
                recorded[track.id].flatMap { clip in
                    track.recordingTarget.clips.contains { $0 === clip } ? clip : nil
                }
            }
            guard let start = clips.map(\.startTime).max(), let earliest = clips.map(\.startTime).min(),
                  let end = clips.map({ $0.startTime + $0.duration }).min(),
                  let latest = clips.map({ $0.startTime + $0.duration }).max(),
                  start - earliest + latest - end > 0,
                  start - earliest < Self.recordedClipTolerance, latest - end < Self.recordedClipTolerance,
                  end - start >= AudioClip.minimumDuration else { continue }
            for clip in clips {
                clip.setTrim(
                    startTime: start, sourceStartTime: clip.sourceStartTime + start - clip.startTime,
                    duration: end - start)
            }
        }
    }

    // MARK: Which clips go together

    /// The rows operated together with `track`: the same row (the track
    /// itself, or the take with the same number) of every audio track in its
    /// group. Only `track` outside a group.
    func groupLanes(of track: AudioTrack) -> [AudioTrack] {
        guard let folder = groupFolder(of: track) else { return [track] }
        return track.kind == .take
            ? tracks.filter { $0.kind == .take && $0.folderID == folder.id && $0.takeNumber == track.takeNumber }
            : audioTracks(in: folder)
    }

    /// The clips edited together with `clip`, itself first: those at the same
    /// place on the group's other rows. Of several at one place, the ones
    /// equally high in the layer order.
    func groupClips(of clip: AudioClip, on track: AudioTrack) -> [(track: AudioTrack, clip: AudioClip)] {
        let start = clip.startTime, end = clip.startTime + clip.duration
        func atSamePlace(on lane: AudioTrack) -> [AudioClip] {
            lane.clips.filter {
                abs($0.startTime - start) <= Self.groupClipTolerance
                    && abs($0.startTime + $0.duration - end) <= Self.groupClipTolerance
            }
        }
        let lanes = groupLanes(of: track)
        guard lanes.count > 1, let rank = atSamePlace(on: track).firstIndex(where: { $0 === clip }) else {
            return [(track, clip)]
        }
        return [(track, clip)] + lanes.compactMap { lane in
            guard lane !== track else { return nil }
            let clips = atSamePlace(on: lane)
            return clips.indices.contains(rank) ? (lane, clips[rank]) : nil
        }
    }

    /// The IDs of `groupClips`, by track.
    func groupClipIDs(of clipID: UUID, on track: AudioTrack) -> [UUID: UUID] {
        guard let clip = track.clips.first(where: { $0.id == clipID }) else { return [track.id: clipID] }
        return Dictionary(groupClips(of: clip, on: track).map { ($0.track.id, $0.clip.id) }, uniquingKeysWith: { first, _ in first })
    }

    /// `targets` in sets of clips that go together (sets of one outside a
    /// group), for edits whose value depends on all of a set.
    func groupedClips(_ targets: [(track: AudioTrack, clip: AudioClip)]) -> [[(track: AudioTrack, clip: AudioClip)]] {
        var done = Set<UUID>()
        return targets.compactMap { target in
            guard !done.contains(target.clip.id) else { return nil }
            let set = groupClips(of: target.clip, on: target.track)
            done.formUnion(set.map(\.clip.id))
            return set
        }
    }

    // MARK: Dragging a clip's handles

    /// Starts a drag of a fade, curve, gain or trim handle: selects the clip
    /// and remembers it and those that go with it as they are now. One undo
    /// step until `endClipHandleEdit`.
    func beginClipHandleEdit(_ clip: AudioClip, on track: AudioTrack) {
        beginClipEdit()
        clipHandleEdit = ClipHandleEdit(groupClips(of: clip, on: track).map(\.clip))
        selectClip(trackId: track.id, clipId: clip.id)
    }

    /// Starts a drag of a clip's start or end edge. Where the clip was split
    /// there and the cut has no fade, the other piece's edge goes along, so
    /// only the place of the cut changes.
    func beginClipTrim(_ clip: AudioClip, on track: AudioTrack, atStart: Bool) {
        beginClipHandleEdit(clip, on: track)
        let edit = ClipHandleEdit(
            groupClips(of: clip, on: track).map(\.clip),
            neighbours: joinedClips(to: clip, on: track, atStart: atStart))
        clipHandleEdit = edit
        trimmedClipIDs = edit.clipIDs
    }

    /// The piece of the same recording that goes on where `clip` starts or
    /// ends, with the clips that go with it in a group; none when its gain is
    /// another, or there is a fade at the cut on any of the tracks.
    private func joinedClips(to clip: AudioClip, on track: AudioTrack, atStart: Bool) -> [AudioClip] {
        func edge(_ clip: AudioClip, atStart: Bool) -> Double {
            atStart ? clip.startTime : clip.startTime + clip.duration
        }
        func hasFade(_ clip: AudioClip, atStart: Bool) -> Bool {
            (atStart ? clip.fadeInDuration : clip.fadeOutDuration) > 0
        }
        guard let neighbour = track.clips.last(where: {
            $0 !== clip && Self.playsOn($0, clip) && $0.gainDB == clip.gainDB
                && abs(edge($0, atStart: !atStart) - edge(clip, atStart: atStart)) < 1e-5
        }) else { return [] }
        let neighbours = groupClips(of: neighbour, on: track).map(\.clip)
        guard !groupClips(of: clip, on: track).contains(where: { hasFade($0.clip, atStart: atStart) }),
              !neighbours.contains(where: { hasFade($0, atStart: !atStart) }) else { return [] }
        return neighbours
    }

    func endClipHandleEdit() {
        // A cut moved with both its pieces stays without a fade.
        let joined = clipHandleEdit.map { $0.hasNeighbours ? $0.clipIDs : [] } ?? []
        clipHandleEdit = nil
        if !trimmedClipIDs.isEmpty { trimmedClipIDs = [] }
        endClipEdit(keepingFadesOf: joined)
        audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
    }

    // MARK: Pasting

    /// Where a clip is in a group, for the clipboard.
    func groupPlace(of track: AudioTrack) -> ClipboardGroupPlace? {
        guard let folder = groupFolder(of: track) else { return nil }
        let owner = parentTrack(ofTake: track) ?? track
        return ClipboardGroupPlace(
            folderID: folder.id, trackID: owner.id, takeNumber: track.kind == .take ? track.takeNumber : nil)
    }

    /// Whether a copied clip belongs to a group (still on) other than the one
    /// `base` is in: clips of a group are pasted inside it only.
    func isPasteBlocked(_ place: ClipboardGroupPlace?, on base: AudioTrack) -> Bool {
        guard let place, folder(withID: place.folderID)?.isGroup == true else { return false }
        return groupFolder(of: base)?.id != place.folderID
    }

    /// Where the clips copied from a group land when pasted on a row of the
    /// same group, by the clips' index on the clipboard: on their own tracks,
    /// from that row down (the track itself, then its takes). Clips not
    /// listed go where they would outside a group.
    func groupPasteLanes(for places: [ClipboardGroupPlace?], base: AudioTrack) -> [Int: AudioTrack] {
        guard let folder = groupFolder(of: base) else { return [:] }
        let groupTracks = audioTracks(in: folder)
        let rows: [Int?] = [nil] + groupTakeNumbers(of: folder).map { $0 }
        func row(_ takeNumber: Int?) -> Int { rows.firstIndex(of: takeNumber) ?? 0 }
        let own = places.map { $0?.folderID == folder.id ? $0 : nil }
        guard let topRow = own.compactMap({ $0 }).map({ row($0.takeNumber) }).min() else { return [:] }
        let baseRow = row(base.kind == .take ? base.takeNumber : nil)
        var lanes: [Int: AudioTrack] = [:]
        for (index, place) in own.enumerated() {
            guard let place, let owner = groupTracks.first(where: { $0.id == place.trackID }) else { continue }
            let number = rows[min(rows.count - 1, baseRow + row(place.takeNumber) - topRow)]
            lanes[index] = number.flatMap { number in takes(of: owner).first { $0.takeNumber == number } } ?? owner
        }
        return lanes
    }

    // MARK: Opening a project

    /// A group whose tracks do not have the same takes (an edited file) is
    /// opened as an ordinary folder.
    func validateGroups() {
        for folder in folders where folder.isGroup {
            let numbers = groupTakeNumbers(of: folder)
            if !audioTracks(in: folder).allSatisfy({ takeNumbers(of: $0) == numbers }) {
                folder.isGroup = false
            }
        }
    }

    // MARK: Messages

    private func showGroupMessage(_ message: String, detail: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = detail
        alert.runModal()
    }

    /// Return and Escape both cancel.
    private func askToContinue(_ message: String, detail: String, button: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = detail
        alert.addButton(withTitle: button).keyEquivalent = ""
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\r"
        return alert.runModal() == .alertFirstButtonReturn
    }
}
