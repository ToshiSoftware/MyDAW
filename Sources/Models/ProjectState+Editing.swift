import Foundation
import SwiftUI
import AppKit

/// A time range selected across adjacent tracks (in top-to-bottom order).
public struct TimeSelection: Equatable {
    public var start: Double
    public var end: Double
    public var trackIDs: [UUID]
}

/// One clip held on the clipboard, positioned relative to the copied block:
/// `timeOffset` from its earliest start, `trackOffset` from its top track.
public struct ClipboardClip {
    let fileURL: URL
    let sourceStartTime: Double
    let duration: Double
    let gainDB: Double
    let isMuted: Bool
    let fadeInDuration: Double
    let fadeOutDuration: Double
    let fadeInCurve: FadeCurve
    let fadeOutCurve: FadeCurve
    let sourceTakeNumber: Int?
    let tempo: ClipTempo
    /// Nil when it was not in a group folder.
    let groupPlace: ClipboardGroupPlace?
    var timeOffset: Double
    var trackOffset: Int
}

// MARK: - Clip selection, time selection, clipboard and group moves

extension ProjectState {
    public var hasSelection: Bool {
        timeSelection != nil || tracks.contains { !$0.selectedClipIDs.isEmpty } || hasMIDISelection
    }

    public var canCopy: Bool {
        hasSelection || !automationSelection.ids.isEmpty
    }

    public var canPaste: Bool {
        clipboard.isEmpty && midiClipboard.isEmpty
            ? automationSelection.clipboard != nil && canPasteAutomationPoints
            : !visibleTracks.isEmpty
    }

    /// Adds the clip (in a group folder with the clips that go with it) to the
    /// selection, or removes it if already selected.
    public func toggleClipSelection(trackId: UUID, clipId: UUID) {
        guard let track = tracks.first(where: { $0.id == trackId }) else { return }
        timeSelection = nil
        clearAutomationSelection()
        let isSelected = track.selectedClipIDs.contains(clipId)
        let together = groupClipIDs(of: clipId, on: track)
        for track in tracks {
            guard let id = together[track.id] else { continue }
            if isSelected {
                track.selectedClipIDs.remove(id)
            } else {
                track.selectedClipIDs.insert(id)
            }
        }
        selectedTrackId = trackId
    }

    public func selectAllClips() {
        timeSelection = nil
        clearAutomationSelection()
        for track in visibleTracks {
            track.selectedClipIDs = Set(track.clips.map(\.id))
            track.selectedMIDIClipIDs = Set(track.midiClips.map(\.id))
        }
    }

    public func clearSelection() {
        clearAutomationSelection()
        clearClipSelection()
    }

    /// Clips and the time range only; selected automation dots stay.
    /// With `keepsTimeSelection` the clips only.
    func clearClipSelection(keepsTimeSelection: Bool = false) {
        if !keepsTimeSelection { timeSelection = nil }
        for track in tracks where !track.selectedClipIDs.isEmpty {
            track.selectedClipIDs = []
        }
        for track in tracks where !track.selectedMIDIClipIDs.isEmpty {
            track.selectedMIDIClipIDs = []
        }
    }

    // MARK: Track geometry (in the "timelineScroll" coordinate space)

    /// Top of a row drawn in the arranger; below the last row when the row
    /// is not drawn.
    public func rowTopY(for rowID: UUID) -> CGFloat {
        var currentY: CGFloat = 0.0
        for row in visibleRows {
            if row.id == rowID {
                return currentY
            }
            currentY += rowHeight(row) + 1.0
        }
        return currentY
    }

    public func trackTopY(for trackID: UUID) -> CGFloat {
        rowTopY(for: trackID)
    }

    /// The track drawn at `y`; nil over a folder's row or outside every row.
    public func trackID(atTimelineY y: CGFloat) -> UUID? {
        var currentY: CGFloat = 0.0
        for row in visibleRows {
            let height = rowHeight(row)
            if y >= currentY && y < currentY + height {
                return row.track?.id
            }
            currentY += height + 1.0
        }
        return nil
    }

    /// Index in `visibleTracks` of the track drawn nearest to `y`.
    private func trackIndex(nearestTimelineY y: CGFloat) -> Int? {
        var best: (index: Int, distance: CGFloat)?
        var trackIndex = 0
        var currentY: CGFloat = 0.0
        for row in visibleRows {
            let height = rowHeight(row)
            if row.track != nil {
                let distance = y < currentY ? currentY - y : max(0.0, y - (currentY + height))
                if best == nil || distance < best!.distance {
                    best = (trackIndex, distance)
                }
                trackIndex += 1
            }
            currentY += height + 1.0
        }
        return best?.index
    }

    // MARK: Marquee (rubber-band) clip selection

    /// Starts a rubber-band selection. With `additive` the clips already
    /// selected stay selected.
    public func beginMarquee(at point: CGPoint, additive: Bool) {
        timeSelection = nil
        marqueeBaseSelection = additive
            ? tracks.reduce(into: [:]) { $0[$1.id] = $1.selectedClipIDs }
            : [:]
        beginAutomationMarquee(additive: additive)
        if let id = trackID(atTimelineY: point.y) {
            selectedTrackId = id
        }
        marqueeRect = CGRect(origin: point, size: .zero)
    }

    /// Selects every clip the rectangle between the two points touches (in a
    /// group folder with the clips that go with it), and
    /// the automation dots in it, of one track only: the first one with dots,
    /// seen from where the drag began.
    public func updateMarquee(from start: CGPoint, to current: CGPoint) {
        let rect = CGRect(
            x: min(start.x, current.x),
            y: min(start.y, current.y),
            width: abs(current.x - start.x),
            height: abs(current.y - start.y)
        )
        marqueeRect = rect
        let startTime = Double(rect.minX / pixelsPerSecond)
        let endTime = Double(rect.maxX / pixelsPerSecond)
        var dots = automationSelection.marqueeBase
        let lanes: [AudioTrack] = current.y < start.y ? visibleTracks.reversed() : visibleTracks
        var selectedByTrack = marqueeBaseSelection
        for track in lanes {
            let top = trackTopY(for: track.id)
            let bottom = top + TrackHeaderView.rowHeight(for: track, scale: trackHeightScale)
            dots = addingAutomationPoints(
                automationPoints(of: track, in: rect.offsetBy(dx: 0, dy: -top), rowHeight: bottom - top),
                of: track, to: dots)
            if rect.minY < bottom && rect.maxY > top {
                for clip in track.clips
                    where clip.startTime < endTime && clip.startTime + clip.duration > startTime {
                    for (trackID, clipID) in groupClipIDs(of: clip.id, on: track) {
                        selectedByTrack[trackID, default: []].insert(clipID)
                    }
                }
            }
        }
        for track in lanes {
            let selected = selectedByTrack[track.id] ?? []
            if track.selectedClipIDs != selected {
                track.selectedClipIDs = selected
            }
        }
        automationSelection.set(dots)
    }

    public func endMarquee() {
        marqueeRect = nil
        marqueeBaseSelection = [:]
    }

    // MARK: Time selection

    /// Whether the time range covers this place.
    func isInTimeSelection(trackID: UUID, time: Double) -> Bool {
        guard let selection = timeSelection else { return false }
        return selection.trackIDs.contains(trackID) && time >= selection.start && time <= selection.end
    }

    public func beginTimeSelection(atTime time: Double, timelineY: CGFloat) {
        guard let index = trackIndex(nearestTimelineY: timelineY) else { return }
        for track in tracks where !track.selectedClipIDs.isEmpty {
            track.selectedClipIDs = []
        }
        timeSelectionAnchor = (snappedTimelineTime(time), index)
        timeSelection = nil
        clearAutomationSelection()
        selectedTrackId = visibleTracks[index].id
    }

    public func updateTimeSelection(toTime time: Double, timelineY: CGFloat) {
        guard let anchor = timeSelectionAnchor,
              let index = trackIndex(nearestTimelineY: timelineY) else { return }
        let current = snappedTimelineTime(time)
        let start = min(anchor.time, current)
        let end = max(anchor.time, current)
        let lanes = visibleTracks
        guard lanes.indices.contains(anchor.trackIndex), lanes.indices.contains(index) else { return }
        // A range stays within one take (number), and one over tracks leaves
        // out the takes between them.
        let anchorLane = lanes[anchor.trackIndex]
        let trackRange = min(anchor.trackIndex, index)...max(anchor.trackIndex, index)
        let selected = anchorLane.kind == .take ? [anchorLane] : lanes[trackRange].filter { $0.kind != .take }
        // In a group folder the range covers every audio track of it, or the
        // take with the same number on each.
        let covered = Set(selected.flatMap(groupLanes(of:)).map(\.id))
        timeSelection = end - start >= 0.01
            ? TimeSelection(start: start, end: end, trackIDs: tracks.map(\.id).filter(covered.contains))
            : nil
        // The dots in the range too: the way to select dots lying over clips.
        // Of one track only: the first one with dots, seen from where the
        // drag began.
        var dots: Set<UUID> = []
        if timeSelection != nil {
            let ordered: [AudioTrack] = index < anchor.trackIndex ? selected.reversed() : selected
            for track in ordered where track.isVolumeAutomationEnabled {
                let found = track.volumeAutomation.filter { $0.time >= start && $0.time <= end }.map(\.id)
                dots = addingAutomationPoints(found, of: track, to: dots)
            }
        }
        automationSelection.set(dots)
    }

    public func endTimeSelection() {
        timeSelectionAnchor = nil
    }

    private var selectedRangeTracks: [AudioTrack] {
        guard let selection = timeSelection else { return [] }
        return tracks.filter { selection.trackIDs.contains($0.id) }
    }

    /// Runs `edit` on every track in the time selection as one undo step.
    private func editTimeSelection(_ edit: (AudioTrack, TimeSelection) -> Void) {
        guard !audioEngine.isRecording, let selection = timeSelection else { return }
        beginClipEdit()
        for track in selectedRangeTracks {
            edit(track, selection)
        }
        endClipEdit()
        audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
    }

    /// Removes the audio inside the selected range (leaving silence).
    public func deleteTimeSelection() {
        editTimeSelection { track, selection in
            track.removeAudio(from: selection.start, to: selection.end)
        }
    }

    /// Keeps only the audio inside the selected range on its tracks.
    public func cropToTimeSelection() {
        editTimeSelection { track, selection in
            track.cropAudio(from: selection.start, to: selection.end)
        }
    }

    /// Splits clips at both edges of the selected range and puts the pieces
    /// cut out on top of their tracks. Nothing moves, so nothing is faded.
    public func splitAtTimeSelection() {
        guard !audioEngine.isRecording, let selection = timeSelection else { return }
        beginClipEdit()
        for track in selectedRangeTracks {
            let before = Set(track.clips.map(\.id))
            _ = track.splitAudio(at: [selection.start, selection.end])
            let cut = track.clips.filter { clip in
                !before.contains(clip.id)
                    && clip.startTime >= selection.start - 1e-3
                    && clip.startTime + clip.duration <= selection.end + 1e-3
            }.map(\.id)
            guard !cut.isEmpty else { continue }
            track.reorderClips(ClipLayering.raising(Set(cut), primary: nil, in: track.clips.map(\.id)))
        }
        endClipEdit(keepingSeamsWithin: selectedRangeTracks.map(\.clips))
        audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
    }

    // MARK: Selected clips

    public func deleteSelectedClips() {
        guard !audioEngine.isRecording, hasSelection else { return }
        beginClipEdit()
        for track in tracks {
            for id in track.selectedClipIDs {
                track.deleteClip(id: id, removeFile: false)
            }
        }
        removeSelectedMIDIClips()
        endClipEdit()
        audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
    }

    // MARK: Selected clips by key (⌘T, ⌘D, ⌘M)

    /// The selected audio clips, track by track.
    private var selectedAudioClips: [(track: AudioTrack, clip: AudioClip)] {
        tracks.flatMap { track in
            track.clips.filter { track.selectedClipIDs.contains($0.id) }.map { (track, $0) }
        }
    }

    /// ⌘T: splits at both edges of the selected range, or else splits the
    /// selected clips (audio and MIDI) at the playhead, like the menus.
    public func splitSelectionAtPlayhead() {
        guard !audioEngine.isRecording else { return }
        if timeSelection != nil {
            splitAtTimeSelection()
            return
        }
        if hasMIDISelection {
            splitSelectedMIDIClips()
        }
        // The menu command on any selected clip acts on the whole selection.
        if let anchor = selectedAudioClips.first {
            splitMenuTargets(trackId: anchor.track.id, clipId: anchor.clip.id)
        }
    }

    /// ⌘D: copies the selected clips (audio and MIDI) as one block whose
    /// start lands on the playhead, each on its own track, as one undo step;
    /// the copies become the selection.
    public func duplicateSelectedClips() {
        guard !audioEngine.isRecording else { return }
        let audio = selectedAudioClips
        let midi = selectedMIDIClips
        let map = tempoMap
        let starts = audio.map(\.clip.startTime) + midi.map { map.seconds(atTick: $0.clip.startTick) }
        guard let blockStart = starts.min() else { return }
        let offset = audioEngine.currentTime - blockStart
        let tickOffset = map.tick(atSeconds: audioEngine.currentTime)
            - map.tick(atSeconds: blockStart)
        beginClipEdit()
        clearSelection()
        for (track, clip) in audio {
            let copy = clip.duplicate(at: max(0.0, clip.startTime + offset))
            track.restoreClip(copy)
            track.selectedClipIDs.insert(copy.id)
        }
        for (track, clip) in midi {
            let copy = clip.duplicate(at: max(0, clip.startTick + tickOffset))
            track.restoreMIDIClip(copy)
            track.selectedMIDIClipIDs.insert(copy.id)
        }
        endClipEdit()
        audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
    }

    /// ⌘M: mutes the selected clips (audio and MIDI), or unmutes them all
    /// when all are muted.
    public func toggleMuteSelectedClips() {
        guard !audioEngine.isRecording else { return }
        let audio = selectedAudioClips.map(\.clip)
        let midi = selectedMIDIClips.map(\.clip)
        guard !audio.isEmpty || !midi.isEmpty else { return }
        let mute = audio.contains { !$0.isMuted } || midi.contains { !$0.isMuted }
        // Audio clips as in their menu: switched in the engine, no undo step.
        for clip in audio where clip.isMuted != mute {
            clip.isMuted = mute
            audioEngine.setClipMuted(clip.id, muted: mute)
        }
        // MIDI clips as in their menu: one undo step.
        if !midi.isEmpty {
            beginClipEdit()
            for clip in midi {
                clip.isMuted = mute
            }
            endClipEdit()
            audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
        }
    }

    // MARK: Clipboard

    /// Copies the selected range, or else the selected clips, along with the
    /// selected automation dots; or the dots alone.
    public func copySelection() {
        if copiesAutomationPoints {
            copySelectedAutomationPoints()
            return
        }
        var copied: [(trackIndex: Int, clip: AudioClip)] = []
        let origin: Double
        let lanes = visibleTracks
        if let selection = timeSelection {
            for track in selectedRangeTracks {
                guard let index = lanes.firstIndex(where: { $0.id == track.id }) else { continue }
                copied += track.clipPieces(from: selection.start, to: selection.end).map { (index, $0) }
            }
            origin = selection.start
        } else {
            for (index, track) in lanes.enumerated() {
                copied += track.clips.filter { track.selectedClipIDs.contains($0.id) }.map { (index, $0) }
            }
            origin = copied.map(\.clip.startTime).min() ?? 0.0
        }
        // MIDI clips are copied as clips only (a time range takes audio).
        if timeSelection == nil {
            copySelectedMIDIClips()
        } else {
            midiClipboard = []
        }
        guard let topIndex = copied.map(\.trackIndex).min() else {
            if !midiClipboard.isEmpty {
                clipboard = []
                let midi = selectedMIDIClips
                copyAutomationPointsWithClips(
                    origin: midi.map { tempoMap.seconds(atTick: $0.clip.startTick) }.min() ?? 0,
                    topIndex: lanes.firstIndex { lane in midi.contains { $0.track === lane } } ?? 0)
            }
            return
        }
        clipboard = copied.map { item in
            ClipboardClip(
                fileURL: item.clip.fileURL,
                sourceStartTime: item.clip.sourceStartTime,
                duration: item.clip.duration,
                gainDB: item.clip.gainDB,
                isMuted: item.clip.isMuted,
                fadeInDuration: item.clip.fadeInDuration,
                fadeOutDuration: item.clip.fadeOutDuration,
                fadeInCurve: item.clip.fadeInCurve,
                fadeOutCurve: item.clip.fadeOutCurve,
                sourceTakeNumber: lanes[item.trackIndex].kind == .take
                    ? lanes[item.trackIndex].takeNumber : item.clip.sourceTakeNumber,
                tempo: item.clip.tempo ?? recordedTempo(of: item.clip, at: tempoMap),
                groupPlace: groupPlace(of: lanes[item.trackIndex]),
                timeOffset: item.clip.startTime - origin,
                trackOffset: item.trackIndex - topIndex
            )
        }
        copyAutomationPointsWithClips(origin: origin, topIndex: topIndex)
    }

    public func cutSelection() {
        guard !audioEngine.isRecording else { return }
        copySelection()
        deleteSelection()
    }

    /// Delete key: everything selected, i.e. the clips or the audio in the
    /// time range, and the automation dots.
    public func deleteSelection() {
        guard !audioEngine.isRecording else { return }
        guard hasSelection else {
            deleteSelectedAutomationPoints()
            return
        }
        // Clips and dots in one undo step: deleting the clips ends the edit.
        beginClipEdit()
        removeSelectedAutomationPoints()
        deleteSelectedClip()
    }

    /// Index in `lanes` of the track a paste starts on: the current track, or
    /// when that is hidden in a closed folder, the first track shown below it.
    func pasteBaseIndex(in lanes: [AudioTrack]) -> Int {
        if let index = lanes.firstIndex(where: { $0.id == selectedTrackId }) {
            return index
        }
        guard let currentRow = rows.firstIndex(where: { $0.id == selectedTrackId }) else { return 0 }
        let below = Set(rows[currentRow...].compactMap { $0.track?.id })
        return lanes.firstIndex(where: { below.contains($0.id) }) ?? max(0, lanes.count - 1)
    }

    /// Pastes at the playhead, with the copied block's top track landing on
    /// the selected track. Tracks below the last one are folded onto it. Clips
    /// copied from a group folder go back to their own tracks in it, in the
    /// selected row (see `groupPasteLanes`), and are not pasted elsewhere.
    public func paste() {
        guard !audioEngine.isRecording, canPaste else { return }
        if clipboard.isEmpty && midiClipboard.isEmpty {
            pasteAutomationPoints()
            return
        }
        let lanes = visibleTracks
        let baseIndex = pasteBaseIndex(in: lanes)
        let pasteTime = audioEngine.currentTime
        let blocked = clipboard.map { isPasteBlocked($0.groupPlace, on: lanes[baseIndex]) }
        if !blocked.isEmpty, blocked.allSatisfy({ $0 }), midiClipboard.isEmpty {
            NSSound.beep()
            return
        }
        beginClipEdit()
        clearSelection()
        let groupLanes = groupPasteLanes(for: clipboard.map(\.groupPlace), base: lanes[baseIndex])
        for (index, item) in clipboard.enumerated() where !blocked[index] {
            let track = groupLanes[index] ?? lanes[min(lanes.count - 1, baseIndex + item.trackOffset)]
            // Audio clips land only on audio tracks.
            guard track.kind.holdsAudioClips else { continue }
            let startTime = pasteTime + item.timeOffset
            let clip = AudioClip(startTime: startTime, fileURL: item.fileURL)
            clip.loadMetadata()
            clip.setTrim(startTime: startTime, sourceStartTime: item.sourceStartTime, duration: item.duration)
            clip.setGainDB(item.gainDB)
            clip.isMuted = item.isMuted
            clip.setFadeInDuration(item.fadeInDuration)
            clip.setFadeOutDuration(item.fadeOutDuration)
            clip.fadeInCurve = item.fadeInCurve
            clip.fadeOutCurve = item.fadeOutCurve
            clip.sourceTakeNumber = track.kind == .take ? nil : item.sourceTakeNumber
            clip.tempo = item.tempo
            track.restoreClip(clip)
            track.selectedClipIDs.insert(clip.id)
        }
        pasteMIDIClipboard(lanes: lanes, baseIndex: baseIndex)
        // Dots copied along with the clips, at the same distance from them.
        let pastedPoints = insertCopiedAutomationPoints()
        endClipEdit()
        automationSelection.set(pastedPoints)
        audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
    }

    // MARK: Clip commands (right-click menu)

    /// The clips a menu opened on `clipId` acts on: the whole selection when
    /// that clip is part of it, otherwise just that clip.
    public func menuTargets(trackId: UUID, clipId: UUID) -> [(track: AudioTrack, clip: AudioClip)] {
        guard let track = tracks.first(where: { $0.id == trackId }),
              let clip = track.clips.first(where: { $0.id == clipId }) else { return [] }
        guard track.selectedClipIDs.contains(clipId) else { return [(track, clip)] }
        return tracks.flatMap { track in
            track.clips.filter { track.selectedClipIDs.contains($0.id) }.map { (track, $0) }
        }
    }

    /// Right-click on a clip: selects it, unless it is already selected (then
    /// the menu acts on the whole selection).
    public func selectForMenu(trackId: UUID, clipId: UUID) {
        guard let track = tracks.first(where: { $0.id == trackId }),
              !track.selectedClipIDs.contains(clipId) else { return }
        selectClip(trackId: trackId, clipId: clipId)
    }

    /// The menu targets the playhead is inside, i.e. those Split cuts.
    public func splittableMenuTargets(trackId: UUID, clipId: UUID) -> [(track: AudioTrack, clip: AudioClip)] {
        let time = audioEngine.currentTime
        return menuTargets(trackId: trackId, clipId: clipId).filter { target in
            let offset = time - target.clip.startTime
            return offset > 0.02 && offset < target.clip.duration - 0.02
        }
    }

    private func menuTargetClips(trackId: UUID, clipId: UUID) -> [AudioClip] {
        selectForMenu(trackId: trackId, clipId: clipId)
        return menuTargets(trackId: trackId, clipId: clipId).map(\.clip)
    }

    /// Runs `edit` on each target clip whose file exists, as one undo step.
    private func editMenuTargets(trackId: UUID, clipId: UUID, _ edit: (AudioClip) -> Void) {
        guard !audioEngine.isRecording else { return }
        let targets = menuTargetClips(trackId: trackId, clipId: clipId)
        beginClipEdit()
        for clip in targets where !clip.isFileMissing {
            edit(clip)
        }
        endClipEdit()
        audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
    }

    /// Mutes every target clip, or unmutes them all when all are muted.
    public func toggleMuteMenuTargets(trackId: UUID, clipId: UUID) {
        guard !audioEngine.isRecording else { return }
        let targets = menuTargetClips(trackId: trackId, clipId: clipId)
        let mute = targets.contains { !$0.isMuted }
        for clip in targets where clip.isMuted != mute {
            clip.isMuted = mute
            audioEngine.setClipMuted(clip.id, muted: mute)
        }
    }

    /// Copies the target clips as one block whose start lands on the
    /// playhead, each on its own track; the copies become the selection.
    public func duplicateMenuTargets(trackId: UUID, clipId: UUID) {
        guard !audioEngine.isRecording else { return }
        selectForMenu(trackId: trackId, clipId: clipId)
        let targets = menuTargets(trackId: trackId, clipId: clipId)
        guard let blockStart = targets.map(\.clip.startTime).min() else { return }
        let offset = audioEngine.currentTime - blockStart
        beginClipEdit()
        clearSelection()
        for (track, clip) in targets {
            let copy = clip.duplicate(at: clip.startTime + offset)
            track.restoreClip(copy)
            track.selectedClipIDs.insert(copy.id)
        }
        endClipEdit()
        audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
    }

    /// Splits the target clips at the playhead (those it is inside); both
    /// halves stay selected.
    public func splitMenuTargets(trackId: UUID, clipId: UUID) {
        guard !audioEngine.isPlaying && !audioEngine.isRecording else { return }
        selectForMenu(trackId: trackId, clipId: clipId)
        let targets = splittableMenuTargets(trackId: trackId, clipId: clipId)
        guard !targets.isEmpty else { return }
        let time = audioEngine.currentTime
        let selectedBefore = tracks.reduce(into: [UUID: Set<UUID>]()) { $0[$1.id] = $1.selectedClipIDs }
        let clipIDsBefore = Set(tracks.flatMap { $0.clips.map(\.id) })
        beginClipEdit()
        for (track, clip) in targets {
            _ = track.splitClip(id: clip.id, at: time)
        }
        for track in tracks {
            let newPieces = track.clips.map(\.id).filter { !clipIDsBefore.contains($0) }
            track.selectedClipIDs = (selectedBefore[track.id] ?? []).union(newPieces)
        }
        endClipEdit()
        audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
    }

    /// The layer order Bring to Top gives each track of the menu targets, for
    /// the tracks where it changes. The clicked clip ends on top even when
    /// more are selected (both halves are after a split).
    private func raisedOrders(trackId: UUID, clipId: UUID) -> [(track: AudioTrack, ids: [UUID])] {
        let targets = Set(menuTargets(trackId: trackId, clipId: clipId).map(\.clip.id))
        // In a group folder the clips that go with the clicked one do the same.
        let clicked = tracks.first { $0.id == trackId }.map { groupClipIDs(of: clipId, on: $0) } ?? [:]
        return tracks.compactMap { track in
            let ids = track.clips.map(\.id)
            let raised = ClipLayering.raising(targets, primary: clicked[track.id] ?? clipId, in: ids)
            return raised == ids ? nil : (track, raised)
        }
    }

    public func canBringMenuTargetsToTop(trackId: UUID, clipId: UUID) -> Bool {
        !raisedOrders(trackId: trackId, clipId: clipId).isEmpty
    }

    /// Puts the target clips above all others on their tracks, the clicked
    /// one on top, as one undo step.
    public func bringMenuTargetsToTop(trackId: UUID, clipId: UUID) {
        guard !audioEngine.isRecording else { return }
        selectForMenu(trackId: trackId, clipId: clipId)
        let orders = raisedOrders(trackId: trackId, clipId: clipId)
        guard !orders.isEmpty else { return }
        beginClipEdit()
        for (track, ids) in orders {
            track.reorderClips(ids)
        }
        endClipEdit()
        audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
    }

    /// The clips under `clipId` that other clips hide completely, topmost first.
    public func hiddenClips(under clipId: UUID, on track: AudioTrack) -> [AudioClip] {
        ClipLayering.hiddenClips(ClipLayering.spans(for: track.clips), under: clipId)
            .compactMap { id in track.clips.first { $0.id == id } }
    }

    /// Selects a hidden clip and puts it on top.
    public func bringHiddenClipToTop(trackId: UUID, clipId: UUID) {
        guard !audioEngine.isRecording else { return }
        selectClip(trackId: trackId, clipId: clipId)
        bringMenuTargetsToTop(trackId: trackId, clipId: clipId)
    }

    /// Deletes the target clips (their files stay on disk) as one undo step.
    public func deleteMenuTargets(trackId: UUID, clipId: UUID) {
        guard !audioEngine.isRecording else { return }
        selectForMenu(trackId: trackId, clipId: clipId)
        let targets = menuTargets(trackId: trackId, clipId: clipId)
        beginClipEdit()
        for (track, clip) in targets {
            track.deleteClip(id: clip.id, removeFile: false)
        }
        endClipEdit()
        audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
    }

    /// Sets each clip's gain so its loudest sample reaches 0 dBFS (within the
    /// clip gain range). The audio file is not changed. Clips that go together
    /// in a group folder change by the same number of dB, the loudest of them
    /// reaching 0 dBFS.
    public func normalizeClips(trackId: UUID, clipId: UUID) {
        guard !audioEngine.isRecording else { return }
        selectForMenu(trackId: trackId, clipId: clipId)
        let sets = groupedClips(menuTargets(trackId: trackId, clipId: clipId))
        beginClipEdit()
        for set in sets {
            let clips = set.map(\.clip).filter { !$0.isFileMissing }
            do {
                try normalizeGain(of: clips)
            } catch {
                print("Failed to normalize \(clips.map(\.fileURL.lastPathComponent)): \(error)")
            }
        }
        endClipEdit()
        audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
    }

    /// Normalize for one clip (also used by external control).
    func normalizeGain(of clip: AudioClip) throws {
        try normalizeGain(of: [clip])
    }

    /// Normalize for clips that keep their balance. One at -∞ stays there,
    /// unless they all are: then they count as 0 dB, as a clip alone does.
    func normalizeGain(of clips: [AudioClip]) throws {
        let peaks = try clips.map { clip in
            // Measure the whole recording, including parts hidden by trimming.
            Double(try ClipAudioProcessing.peakAmplitude(
                of: clip.fileURL,
                sourceStartTime: 0.0,
                duration: max(clip.originalDuration, clip.sourceStartTime + clip.duration)
            ))
        }
        let areAllSilenced = clips.allSatisfy { !$0.gainDB.isFinite }
        let members = zip(clips, peaks).compactMap { clip, peak -> (clip: AudioClip, gainDB: Double, peak: Double)? in
            if clip.gainDB.isFinite { return (clip, clip.gainDB, peak) }
            return areAllSilenced ? (clip, 0, peak) : nil
        }
        guard let toFullScale = members.filter({ $0.peak > 0 }).map({ -20.0 * log10($0.peak) - $0.gainDB }).min(),
              let highest = members.map(\.gainDB).max() else { return }
        // The highest gain stops them all, or the balance would change.
        let change = min(toFullScale, AudioClip.maximumGainDB - highest)
        for member in members {
            member.clip.setGainDB(member.gainDB + change)
        }
    }

    /// Replaces each clip's audio with a reversed copy written next to the
    /// recordings. Fades swap ends with the audio. The original file is left
    /// in place, so Undo simply points the clip back at it.
    public func reverseClips(trackId: UUID, clipId: UUID) {
        var failures: [String] = []
        editMenuTargets(trackId: trackId, clipId: clipId) { clip in
            do {
                try reverseAudio(of: clip)
            } catch {
                failures.append("\(clip.fileURL.lastPathComponent): \(error.localizedDescription)")
            }
        }
        guard !failures.isEmpty else { return }
        print("Failed to reverse \(failures)")
        let listed = failures.prefix(5).joined(separator: "\n") + (failures.count > 5 ? "\n…" : "")
        presentLater(String(localized: "Some clips could not be reversed.") + "\n\n" + listed)
    }

    /// Reverse for one clip (also used by external control).
    func reverseAudio(of clip: AudioClip) throws {
        let trackName = tracks.first { $0.clips.contains { $0 === clip } }.map(recordingName(for:)) ?? ""
        let destination = RecordingFileName.nextURL(
            in: audioEngine.recordingsDirectory,
            stem: "Reverse_" + RecordingFileName.cleanTrackName(trackName)
        )
        do {
            try FileManager.default.createDirectory(
                at: audioEngine.recordingsDirectory,
                withIntermediateDirectories: true
            )
            try ClipAudioProcessing.writeReversed(
                from: clip.fileURL,
                sourceStartTime: clip.sourceStartTime,
                duration: clip.duration,
                to: destination
            )
        } catch {
            // Not left behind half written.
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        let fadeIn = (clip.fadeInDuration, clip.fadeInCurve)
        let fadeOut = (clip.fadeOutDuration, clip.fadeOutCurve)
        clip.setTrim(startTime: clip.startTime, sourceStartTime: 0.0, duration: clip.duration)
        let follows = clip.followsTempo
        clip.replaceFile(with: destination)
        // The new file is at the tempo it was made at.
        clip.tempo = recordedTempo(of: clip, at: tempoMap)
        clip.tempo?.follows = follows
        clip.setFadeInDuration(fadeOut.0)
        clip.fadeInCurve = fadeOut.1
        clip.setFadeOutDuration(fadeIn.0)
        clip.fadeOutCurve = fadeIn.1
    }

    /// Removes runs of silence (every sample at or below the chosen level, as
    /// in the parts of a stem the other DAW never recorded) of at least the
    /// chosen length: each clip is split around them, the silent pieces are
    /// dropped and the new edges get a short fade. The audio files are not
    /// changed. Clips that go together in a group folder are cut alike, where
    /// all of them are silent.
    public func stripSilenceClips(trackId: UUID, clipId: UUID) {
        guard !audioEngine.isRecording else { return }
        selectForMenu(trackId: trackId, clipId: clipId)
        let targets = menuTargets(trackId: trackId, clipId: clipId).filter { !$0.clip.isFileMissing }
        guard !targets.isEmpty, let settings = askStripSilenceSettings() else { return }
        beginClipEdit()
        for set in groupedClips(targets) {
            stripSilence(set, settings)
        }
        endClipEdit()
        audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
    }

    typealias StripSilenceSettings = (thresholdDB: Double, minimumDuration: Double, fadeDuration: Double)

    /// Strip Silence for one clip, or for clips of a group that go together.
    func stripSilence(_ set: [(track: AudioTrack, clip: AudioClip)], _ settings: StripSilenceSettings) {
        guard let length = set.first?.clip.duration else { return }
        var common: [Range<Double>]?
        for (_, clip) in set where !clip.isFileMissing {
            do {
                let found = try ClipAudioProcessing.silenceRanges(
                    of: clip.fileURL,
                    sourceStartTime: clip.sourceStartTime,
                    duration: clip.duration,
                    thresholdDB: settings.thresholdDB,
                    minimumDuration: settings.minimumDuration
                )
                guard set.count > 1 else {
                    common = found
                    break
                }
                // Ends that differ by less than the tolerance are one place.
                let silences = found.map { range in
                    range.upperBound >= clip.duration - Self.groupClipTolerance
                        ? range.lowerBound..<max(range.lowerBound, length) : range
                }
                common = common.map { ClipAudioProcessing.commonRanges($0, silences) } ?? silences
            } catch {
                print("Failed to strip silence from \(clip.fileURL.lastPathComponent): \(error)")
                return
            }
        }
        // What two clips have in common may be shorter than the minimum.
        let silences = (common ?? []).filter {
            set.count == 1 || $0.upperBound - $0.lowerBound >= settings.minimumDuration - 1e-6
        }
        guard !silences.isEmpty else { return }
        for (track, clip) in set {
            // The fades lie outside the detected sound, reaching into the
            // silence. Each silence is at least the minimum length, so at most
            // half of it on each side keeps neighbouring pieces apart.
            let fade = min(settings.fadeDuration, settings.minimumDuration / 2)
            let clipEnd = clip.startTime + clip.duration
            // The sound between the silences (in seconds from the clip start),
            // then widened by the fade on edges that border a silence.
            var soundRanges: [(start: Double, end: Double)] = []
            var soundStart = 0.0
            for silence in silences {
                if silence.lowerBound > soundStart { soundRanges.append((soundStart, silence.lowerBound)) }
                soundStart = silence.upperBound
            }
            if soundStart < length { soundRanges.append((soundStart, length)) }
            let keptRanges = soundRanges.map { range in
                (start: range.start > 0 ? clip.startTime + max(0, range.start - fade) : clip.startTime,
                 end: range.end < length ? min(clipEnd, clip.startTime + range.end + fade) : clipEnd)
            }
            let pieces = keptRanges.compactMap { range -> AudioClip? in
                guard let piece = clip.piece(from: range.start, to: range.end) else { return nil }
                // Edges shared with the original clip keep its fades.
                let pieceFade = min(fade, piece.duration / 2)
                if range.start > clip.startTime { piece.setFadeInDuration(pieceFade) }
                if range.end < clipEnd { piece.setFadeOutDuration(pieceFade) }
                return piece
            }
            track.replaceClip(id: clip.id, with: pieces)
            track.selectedClipIDs.formUnion(pieces.map(\.id))
        }
    }

    private static let stripSilenceThresholdKey = "MyDAW.stripSilenceThresholdDB"
    private static let stripSilenceMinimumKey = "MyDAW.stripSilenceMinimumDuration"
    private static let stripSilenceFadeKey = "MyDAW.stripSilenceFadeMilliseconds"

    /// Asks for the silence level (dBFS), the shortest silence to remove
    /// (seconds) and the fade length (ms); the last values are remembered.
    /// Nil when cancelled.
    private func askStripSilenceSettings() -> (thresholdDB: Double, minimumDuration: Double, fadeDuration: Double)? {
        let defaults = UserDefaults.standard
        let thresholdField = NSTextField(string: Self.formatSetting(
            defaults.object(forKey: Self.stripSilenceThresholdKey) as? Double ?? -72.0))
        let minimumField = NSTextField(string: Self.formatSetting(
            defaults.object(forKey: Self.stripSilenceMinimumKey) as? Double ?? 1.0))
        let fadeField = NSTextField(string: Self.formatSetting(
            defaults.object(forKey: Self.stripSilenceFadeKey) as? Double ?? 10.0))
        for field in [thresholdField, minimumField, fadeField] {
            field.alignment = .right
            field.translatesAutoresizingMaskIntoConstraints = false
            field.widthAnchor.constraint(equalToConstant: 80).isActive = true
            field.heightAnchor.constraint(equalToConstant: 22).isActive = true
        }
        let grid = NSGridView(views: [
            [NSTextField(labelWithString: String(localized: "Silence level:")), thresholdField,
             NSTextField(labelWithString: String(localized: "dB or lower"))],
            [NSTextField(labelWithString: String(localized: "Minimum silence length:")), minimumField,
             NSTextField(labelWithString: String(localized: "seconds"))],
            [NSTextField(labelWithString: String(localized: "Fade in/out:")), fadeField,
             NSTextField(labelWithString: String(localized: "ms"))]
        ])
        grid.column(at: 0).xPlacement = .trailing
        // Without these the rows stretch unevenly and the fields differ in height.
        grid.yPlacement = .center
        grid.rowAlignment = .none
        grid.rowSpacing = 8
        grid.frame = NSRect(origin: .zero, size: grid.fittingSize)

        let alert = NSAlert()
        alert.messageText = String(localized: "Strip Silence")
        alert.informativeText = String(localized: "Removes parts where every sample stays at or below the silence level for at least the given length, such as the unrecorded parts of stems from another DAW. The clips are split there and the silent pieces are deleted.")
        alert.accessoryView = grid
        alert.addButton(withTitle: String(localized: "Strip Silence"))
        let cancelButton = alert.addButton(withTitle: String(localized: "Cancel"))
        cancelButton.keyEquivalent = "\u{1b}"
        alert.window.initialFirstResponder = thresholdField

        while alert.runModal() == .alertFirstButtonReturn {
            let parse = { (field: NSTextField) in
                Double(field.stringValue.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "."))
            }
            guard let thresholdDB = parse(thresholdField), thresholdDB >= -144, thresholdDB <= 0,
                  let minimum = parse(minimumField), minimum.isFinite, minimum >= 0.01,
                  let fadeMilliseconds = parse(fadeField), fadeMilliseconds.isFinite,
                  fadeMilliseconds >= 0, fadeMilliseconds <= 10_000 else {
                NSSound.beep()
                continue
            }
            defaults.set(thresholdDB, forKey: Self.stripSilenceThresholdKey)
            defaults.set(minimum, forKey: Self.stripSilenceMinimumKey)
            defaults.set(fadeMilliseconds, forKey: Self.stripSilenceFadeKey)
            return (thresholdDB, minimum, fadeMilliseconds / 1000.0)
        }
        return nil
    }

    private static func formatSetting(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(value)
    }

    // MARK: Group move (dragging one of several selected clips)

    /// Remembers where every selected clip starts so they can move together.
    public func beginGroupDrag() {
        groupDragStarts = [:]
        dragCopyIDs = []
        for track in tracks {
            for clip in track.clips where track.selectedClipIDs.contains(clip.id) {
                groupDragStarts[clip.id] = clip.startTime
            }
        }
    }

    /// Option-drag: leaves a copy of every selected clip at its current place,
    /// just below the original, while the originals go on being dragged.
    public func duplicateSelectedClipsInPlace() {
        for track in tracks {
            for clip in track.clips where track.selectedClipIDs.contains(clip.id) {
                let copy = clip.duplicate(at: clip.startTime)
                dragCopyIDs.insert(copy.id)
                track.insertClip(copy, below: clip.id)
            }
        }
    }

    /// Shifts every selected clip by `delta` seconds from where the drag began,
    /// limited so none moves before zero.
    public func updateGroupDrag(delta: Double) {
        let earliest = groupDragStarts.values.min() ?? 0.0
        let clampedDelta = max(-earliest, delta)
        for track in tracks {
            for clip in track.clips {
                if let start = groupDragStarts[clip.id] {
                    clip.startTime = start + clampedDelta
                }
            }
        }
    }

    /// Whether a drag of the selected clips stays in their lanes: clips in a
    /// group folder move in time only.
    var isSelectionFixedToLanes: Bool {
        tracks.contains { !$0.selectedClipIDs.isEmpty && groupFolder(of: $0) != nil }
    }

    /// True when every selected clip has a track `trackDelta` tracks away.
    func canMoveSelectedClips(trackDelta: Int) -> Bool {
        guard trackDelta == 0 || !isSelectionFixedToLanes else { return false }
        let lanes = visibleTracks
        return lanes.indices.allSatisfy { index in
            lanes[index].selectedClipIDs.isEmpty
                || (lanes.indices.contains(index + trackDelta) && lanes[index + trackDelta].kind.holdsAudioClips)
        }
    }

    /// The clips layered in `track`'s lane, in layer order. While clips are
    /// dragged to another track they already count there (on top, where they
    /// will land) and no longer in the track they came from.
    public func layeringClips(for track: AudioTrack) -> [AudioClip] {
        guard let preview = clipDragPreview, preview.trackDelta != 0 else { return track.clips }
        let lanes = visibleTracks
        guard let index = lanes.firstIndex(where: { $0 === track }) else { return track.clips }
        var clips = track.clips.filter { !preview.clipIDs.contains($0.id) }
        let sourceIndex = index - preview.trackDelta
        if lanes.indices.contains(sourceIndex) {
            clips += lanes[sourceIndex].clips.filter { preview.clipIDs.contains($0.id) }
        }
        return clips
    }

    /// Moves the selected clips `trackDelta` tracks down (up when negative),
    /// provided every one of them has a track to land on.
    public func endGroupDrag(trackDelta: Int) {
        defer {
            groupDragStarts = [:]
            dragCopyIDs = []
        }
        guard trackDelta != 0, canMoveSelectedClips(trackDelta: trackDelta) else {
            // A copy exactly under its original would only be hidden there.
            let isMoved = tracks.contains { track in
                track.clips.contains { clip in groupDragStarts[clip.id].map { $0 != clip.startTime } ?? false }
            }
            if !isMoved {
                for track in tracks where track.clips.contains(where: { dragCopyIDs.contains($0.id) }) {
                    track.replaceClips(track.clips.filter { !dragCopyIDs.contains($0.id) })
                }
            }
            return
        }
        var moves: [(clipID: UUID, from: AudioTrack, to: AudioTrack)] = []
        let lanes = visibleTracks
        for (index, track) in lanes.enumerated() {
            for id in track.selectedClipIDs {
                let destination = index + trackDelta
                guard lanes.indices.contains(destination) else { return }
                moves.append((id, track, lanes[destination]))
            }
        }
        for move in moves {
            guard let clip = move.from.removeClipForTransfer(id: move.clipID) else { continue }
            Self.updateSourceTake(of: clip, from: move.from, to: move.to)
            move.to.restoreClip(clip)
            move.to.selectedClipIDs.insert(clip.id)
        }
        if let destination = moves.first?.to {
            selectedTrackId = destination.id
        }
    }
}
