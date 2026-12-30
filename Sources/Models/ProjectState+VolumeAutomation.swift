import AppKit

/// Copied automation dots, line by line, at the times they were copied from.
struct AutomationClipboard {
    struct Line {
        /// Tracks below the top one copied (with clips: counted as theirs);
        /// nil for the master's line.
        let trackIndex: Int?
        let points: [VolumeAutomationPoint]
    }
    /// The time that lands on the playhead: the first dot's, or the start of
    /// the block copied with clips.
    let origin: Double
    let lines: [Line]
}

/// The selected automation dots (their ids), all on one line: a track's or
/// the master's. An object of its own, observed only by the lines: published
/// on the project, a click on a dot would rebuild every clip.
@MainActor
public final class AutomationSelection: ObservableObject {
    @Published public private(set) var ids: Set<UUID> = []
    /// Dots that stay selected during a rubber-band selection with ⇧.
    var marqueeBase: Set<UUID> = []
    /// The lines as they were when the current drag of dots began.
    var dragStarts: [(owner: any VolumeAutomationOwner, points: [VolumeAutomationPoint])] = []

    /// The dots copied last, alone or along with clips.
    var clipboard: AutomationClipboard?
    /// The master's lane was clicked after any track: dots are pasted there.
    @Published public private(set) var isMasterTarget = false

    func setMasterTarget(_ isTarget: Bool) {
        if isTarget != isMasterTarget { isMasterTarget = isTarget }
    }

    func set(_ newIDs: Set<UUID>) {
        if newIDs != ids { ids = newIDs }
    }
}

// MARK: - Volume automation (the [A] button and the blue line)

extension ProjectState {
    /// A dot may not reach its neighbour: the line stays a function of time.
    private static let minimumPointSpacing = 0.001

    public func toggleVolumeAutomation<Owner: VolumeAutomationOwner>(for owner: Owner) {
        owner.isVolumeAutomationEnabled.toggle()
        if !owner.isVolumeAutomationEnabled {
            automationSelection.set(automationSelection.ids.subtracting(owner.volumeAutomation.map(\.id)))
            if owner is MasterVolumeAutomation { automationSelection.setMasterTarget(false) }
        }
        updateEngine(for: owner)
    }

    // MARK: Selected dots

    /// The lines in view, whose dots can be selected.
    private var shownAutomationOwners: [any VolumeAutomationOwner] {
        let master = audioEngine.masterAutomation
        return visibleTracks.filter(\.isVolumeAutomationEnabled)
            + (master.isVolumeAutomationEnabled ? [master] : [])
    }

    public func clearAutomationSelection() {
        automationSelection.set([])
    }

    /// The line the dots `ids` are on; nil when none of them is in view.
    private func automationOwner(of ids: Set<UUID>) -> (any VolumeAutomationOwner)? {
        guard !ids.isEmpty else { return nil }
        return shownAutomationOwners.first { $0.volumeAutomation.contains { ids.contains($0.id) } }
    }

    /// `ids` with the dots `found` on the line of `owner`. Only dots of one
    /// line are selected together: while `ids` has dots of another line, it
    /// stays as it is. Dots no longer in view are dropped.
    func addingAutomationPoints(_ found: [UUID], of owner: any VolumeAutomationOwner, to ids: Set<UUID>) -> Set<UUID> {
        guard !found.isEmpty else { return ids }
        guard let current = automationOwner(of: ids) else { return Set(found) }
        return current === owner ? ids.union(found) : ids
    }

    /// Selects one dot, or with `toggle` adds it to the selection or takes it
    /// out; a dot on another line than the selected ones is not added (nothing
    /// changes). Clips are deselected, so that the keys mean the dots (a time
    /// range stays with `toggle`). Its track becomes the current one, as with
    /// a click on a clip.
    public func selectAutomationPoint<Owner: VolumeAutomationOwner>(of owner: Owner, id: UUID, toggle: Bool = false) {
        let ids = automationSelection.ids
        if toggle, let current = automationOwner(of: ids), current !== owner { return }
        clearClipSelection(keepsTimeSelection: toggle)
        if let track = owner as? AudioTrack {
            selectedTrackId = track.id
        } else {
            automationSelection.setMasterTarget(true)
        }
        if !toggle {
            automationSelection.set([id])
        } else if ids.contains(id) {
            automationSelection.set(ids.subtracting([id]))
        } else {
            automationSelection.set(addingAutomationPoints([id], of: owner, to: ids))
        }
    }

    func beginAutomationMarquee(additive: Bool) {
        automationSelection.marqueeBase = additive ? automationSelection.ids : []
    }

    /// The dots of `owner` inside `rect`, given from the lane's top left.
    func automationPoints<Owner: VolumeAutomationOwner>(of owner: Owner, in rect: CGRect, rowHeight: CGFloat) -> [UUID] {
        guard owner.isVolumeAutomationEnabled, rect.maxY >= 0, rect.minY <= rowHeight else { return [] }
        let scale = AutomationLaneScale(height: rowHeight)
        return owner.volumeAutomation.filter { point in
            let x = CGFloat(point.time) * pixelsPerSecond
            let y = scale.y(forLevel: point.level)
            return x >= rect.minX && x <= rect.maxX && y >= rect.minY && y <= rect.maxY
        }.map(\.id)
    }

    /// Rubber-band selection in the master's lane, which holds only dots.
    func updateMasterAutomationMarquee(_ rect: CGRect, rowHeight: CGFloat) {
        let master = audioEngine.masterAutomation
        automationSelection.set(addingAutomationPoints(
            automationPoints(of: master, in: rect, rowHeight: rowHeight),
            of: master, to: automationSelection.marqueeBase))
    }

    /// Starts dragging the selected dots; the caller has begun the edit.
    func beginAutomationDrag(keepsTimeSelection: Bool = false) {
        clearClipSelection(keepsTimeSelection: keepsTimeSelection)
        let ids = automationSelection.ids
        automationSelection.dragStarts = shownAutomationOwners
            .filter { $0.volumeAutomation.contains { ids.contains($0.id) } }
            .map { ($0, $0.volumeAutomation) }
    }

    /// Moves the selected dots by this much from where the drag began. In
    /// time they stop together at the first dot that is not selected (or the
    /// song's start); in level each stops at the top or bottom by itself, and
    /// regains its distance from the others when the drag goes back. A dot at
    /// -∞ stays silent (the end of a fade-out) unless it is the one dragged.
    func dragAutomationSelection(draggedID: UUID, timeOffset: Double, levelOffset: Double) {
        let ids = automationSelection.ids
        let starts = automationSelection.dragStarts
        let offset = VolumeAutomationScale.groupTimeOffset(
            timeOffset, moving: ids, in: starts.map(\.points), spacing: Self.minimumPointSpacing)
        for start in starts {
            let moved = start.points.map { point -> VolumeAutomationPoint in
                guard ids.contains(point.id) else { return point }
                var point = point
                point.time = max(0, point.time + offset)
                if point.level > 0 || point.id == draggedID {
                    point.level = VolumeAutomationScale.clamped(point.level + levelOffset)
                }
                return point
            }
            guard moved != start.owner.volumeAutomation else { continue }
            start.owner.volumeAutomation = moved
            updateEngine(for: start.owner)
        }
    }

    func endAutomationDrag() {
        automationSelection.dragStarts = []
    }

    // MARK: Copying dots (⌘C / ⌘X / ⌘V)

    /// Whether Copy and Cut mean the selected dots alone: with clips, or audio
    /// in the time range, the dots are copied along with them.
    var copiesAutomationPoints: Bool {
        guard !automationSelection.ids.isEmpty, !tracks.contains(where: { !$0.selectedClipIDs.isEmpty }),
              !hasMIDISelection else { return false }
        guard let range = timeSelection else { return true }
        return !tracks.contains { track in
            range.trackIDs.contains(track.id)
                && track.clips.contains { $0.startTime < range.end && $0.startTime + $0.duration > range.start }
        }
    }

    /// Copies the selected dots, in place of any copied clips. The top line
    /// they are on becomes the one a paste starts on, so that pasting at once
    /// puts them back on their own lines.
    public func copySelectedAutomationPoints() {
        let ids = automationSelection.ids
        let lanes = automationPasteLanes
        var lines: [AutomationClipboard.Line] = []
        for (index, track) in lanes.enumerated() where track.isVolumeAutomationEnabled {
            let points = VolumeAutomationScale.copies(of: ids, in: track.volumeAutomation)
            if !points.isEmpty { lines.append(.init(trackIndex: index, points: points)) }
        }
        let master = audioEngine.masterAutomation
        if master.isVolumeAutomationEnabled {
            let points = VolumeAutomationScale.copies(of: ids, in: master.volumeAutomation)
            if !points.isEmpty { lines.append(.init(trackIndex: nil, points: points)) }
        }
        guard let origin = lines.compactMap(\.points.first?.time).min() else { return }
        let top = lines.compactMap(\.trackIndex).min()
        if let top {
            selectedTrackId = lanes[top].id
        } else {
            automationSelection.setMasterTarget(true)
        }
        clipboard = []
        midiClipboard = []
        automationSelection.clipboard = AutomationClipboard(origin: origin, lines: lines.map { line in
            .init(trackIndex: line.trackIndex.map { $0 - (top ?? 0) }, points: line.points)
        })
    }

    /// Puts the selected dots on the clipboard along with the clips just
    /// copied, whose block starts at `origin` on the visible track `topIndex`.
    func copyAutomationPointsWithClips(origin: Double, topIndex: Int) {
        automationSelection.clipboard = nil
        let ids = automationSelection.ids
        guard let owner = automationOwner(of: ids) else { return }
        let points = VolumeAutomationScale.copies(of: ids, in: owner.volumeAutomation)
        guard let first = points.first else { return }
        // A dot before the first clip, or on a track above it, begins the block.
        let timeShift = max(0, origin - first.time)
        var trackShift = 0
        var trackIndex: Int?
        if let track = owner as? AudioTrack, let index = visibleTracks.firstIndex(where: { $0 === track }) {
            trackShift = max(0, topIndex - index)
            trackIndex = index - (topIndex - trackShift)
        }
        if timeShift > 0 || trackShift > 0 {
            for index in clipboard.indices {
                clipboard[index].timeOffset += timeShift
                clipboard[index].trackOffset += trackShift
            }
            let tickShift = tempoMap.tick(atSeconds: origin) - tempoMap.tick(atSeconds: origin - timeShift)
            for index in midiClipboard.indices {
                midiClipboard[index].tickOffset += tickShift
                midiClipboard[index].trackOffset += trackShift
            }
        }
        automationSelection.clipboard = AutomationClipboard(
            origin: origin - timeShift, lines: [.init(trackIndex: trackIndex, points: points)])
    }

    /// The tracks dots can be pasted on: takes have no line.
    private var automationPasteLanes: [AudioTrack] {
        visibleTracks.filter { $0.kind != .take }
    }

    /// Where each copied line would go: one line to the current track, or to
    /// the master when that was clicked last; several to the current track
    /// and those below it, the master's own to the master. Lines whose [A] is
    /// off take nothing.
    private var automationPasteTargets: [(owner: any VolumeAutomationOwner, points: [VolumeAutomationPoint])] {
        guard let lines = automationSelection.clipboard?.lines else { return [] }
        let master = audioEngine.masterAutomation
        if !clipboard.isEmpty || !midiClipboard.isEmpty {
            // Along with clips: on the track their part of the block lands on
            // (a take's line is its track's).
            let lanes = visibleTracks
            guard !lanes.isEmpty else { return [] }
            return lines.compactMap { line in
                let owner: any VolumeAutomationOwner
                if let trackIndex = line.trackIndex {
                    let track = lanes[min(lanes.count - 1, pasteBaseIndex(in: lanes) + trackIndex)]
                    owner = parentTrack(ofTake: track) ?? track
                } else {
                    owner = master
                }
                return owner.isVolumeAutomationEnabled ? (owner, line.points) : nil
            }
        }
        let lanes = automationPasteLanes
        var currentID = selectedTrackId
        if let take = tracks.first(where: { $0.id == currentID }), let parent = parentTrack(ofTake: take) {
            currentID = parent.id
        }
        let base = lanes.firstIndex { $0.id == currentID }
        return lines.compactMap { line in
            let owner: any VolumeAutomationOwner
            if lines.count == 1 ? automationSelection.isMasterTarget : line.trackIndex == nil {
                owner = master
            } else {
                guard let base, !automationSelection.isMasterTarget,
                      lanes.indices.contains(base + (line.trackIndex ?? 0)) else { return nil }
                owner = lanes[base + (line.trackIndex ?? 0)]
            }
            return owner.isVolumeAutomationEnabled ? (owner, line.points) : nil
        }
    }

    public var canPasteAutomationPoints: Bool { !automationPasteTargets.isEmpty }

    /// Pastes the copied dots with the first one on the playhead. Dots
    /// already in the time they cover are replaced. The new dots become the
    /// selection.
    func pasteAutomationPoints() {
        guard !audioEngine.isRecording, canPasteAutomationPoints else { return }
        beginClipEdit()
        let pastedIDs = insertCopiedAutomationPoints()
        endClipEdit()
        clearClipSelection()
        automationSelection.set(pastedIDs)
    }

    /// Puts the copied dots on their lines, within the caller's edit. Returns
    /// the new dots.
    func insertCopiedAutomationPoints() -> Set<UUID> {
        guard let origin = automationSelection.clipboard?.origin else { return [] }
        let offset = audioEngine.currentTime - origin
        var pastedIDs: Set<UUID> = []
        for target in automationPasteTargets {
            let points = target.points.map {
                VolumeAutomationPoint(time: $0.time + offset, level: $0.level, curve: $0.curve)
            }
            pastedIDs.formUnion(points.map(\.id))
            target.owner.volumeAutomation = VolumeAutomationScale.line(
                target.owner.volumeAutomation, replacedBy: points, spacing: Self.minimumPointSpacing)
            updateEngine(for: target.owner)
        }
        return pastedIDs
    }

    /// The dots alone, from a selected dot's menu. False when no dot is selected.
    @discardableResult
    public func deleteSelectedAutomationPoints() -> Bool {
        let ids = automationSelection.ids
        let owners = shownAutomationOwners.filter { $0.volumeAutomation.contains { ids.contains($0.id) } }
        guard !owners.isEmpty else { return false }
        beginClipEdit()
        removeSelectedAutomationPoints()
        endClipEdit()
        return true
    }

    /// Takes the selected dots away, within the caller's edit.
    func removeSelectedAutomationPoints() {
        let ids = automationSelection.ids
        for owner in shownAutomationOwners where owner.volumeAutomation.contains(where: { ids.contains($0.id) }) {
            owner.volumeAutomation.removeAll { ids.contains($0.id) }
            updateEngine(for: owner)
        }
        clearAutomationSelection()
    }

    private func updateEngine<Owner: VolumeAutomationOwner>(for owner: Owner) {
        if let track = owner as? AudioTrack {
            audioEngine.updateVolumeAutomation(of: track)
        } else {
            audioEngine.updateMasterVolumeAutomation()
        }
    }

    /// Adds a dot on the line at `time`, leaving the line's shape as it is.
    /// Returns its id, or nil when a dot is already there.
    @discardableResult
    public func addVolumeAutomationPoint<Owner: VolumeAutomationOwner>(to owner: Owner, at time: Double) -> UUID? {
        guard !owner.volumeAutomation.contains(where: { abs($0.time - time) < Self.minimumPointSpacing }) else {
            return nil
        }
        var point = VolumeAutomationPoint(
            time: time,
            level: VolumeAutomationScale.level(at: time, in: owner.volumeAutomation)
        )
        let index = owner.volumeAutomation.firstIndex { $0.time > time } ?? owner.volumeAutomation.count
        // Inside a curved segment: both halves keep the curve's shape.
        if index > 0, index < owner.volumeAutomation.count, owner.volumeAutomation[index - 1].curve != 0 {
            let before = owner.volumeAutomation[index - 1]
            let span = owner.volumeAutomation[index].time - before.time
            if span > 0 {
                let split = VolumeAutomationScale.splitCurve(before.curve, at: (time - before.time) / span)
                owner.volumeAutomation[index - 1].curve = split.before
                point.curve = split.after
            }
        }
        owner.volumeAutomation.insert(point, at: index)
        updateEngine(for: owner)
        return point.id
    }

    /// Bends the line from dot `id` to the next one (-1…1, 0 straight).
    public func setVolumeAutomationCurve<Owner: VolumeAutomationOwner>(of owner: Owner, id: UUID, curve: Double) {
        guard let index = owner.volumeAutomation.firstIndex(where: { $0.id == id }) else { return }
        let curve = VolumeAutomationScale.clampedCurve(curve)
        guard owner.volumeAutomation[index].curve != curve else { return }
        owner.volumeAutomation[index].curve = curve
        updateEngine(for: owner)
    }

    /// From the line's right-click menu: the segment becomes straight again.
    public func straightenVolumeAutomationCurve<Owner: VolumeAutomationOwner>(of owner: Owner, id: UUID) {
        beginClipEdit()
        setVolumeAutomationCurve(of: owner, id: id, curve: 0)
        endClipEdit()
    }

    /// Moves a dot, keeping it between its neighbours.
    public func moveVolumeAutomationPoint<Owner: VolumeAutomationOwner>(of owner: Owner, id: UUID, time: Double, level: Double) {
        guard let index = owner.volumeAutomation.firstIndex(where: { $0.id == id }) else { return }
        var earliest = 0.0
        var latest = Double.infinity
        if index > 0 { earliest = owner.volumeAutomation[index - 1].time + Self.minimumPointSpacing }
        if index + 1 < owner.volumeAutomation.count {
            latest = owner.volumeAutomation[index + 1].time - Self.minimumPointSpacing
        }
        var point = owner.volumeAutomation[index]
        point.time = min(latest, max(earliest, time))
        point.level = VolumeAutomationScale.clamped(level)
        guard point != owner.volumeAutomation[index] else { return }
        owner.volumeAutomation[index] = point
        updateEngine(for: owner)
    }

    public func deleteVolumeAutomationPoint<Owner: VolumeAutomationOwner>(of owner: Owner, id: UUID) {
        beginClipEdit()
        owner.volumeAutomation.removeAll { $0.id == id }
        endClipEdit()
        updateEngine(for: owner)
    }

    /// From a dot's right-click menu: asks for the level in dB.
    public func enterVolumeAutomationLevel<Owner: VolumeAutomationOwner>(of owner: Owner, id: UUID) {
        guard let point = owner.volumeAutomation.first(where: { $0.id == id }) else { return }
        let field = NSTextField(string: Self.editableText(forLevel: point.level))
        field.frame = NSRect(x: 0, y: 0, width: 120, height: 22)

        let alert = NSAlert()
        alert.messageText = String(localized: "Automation Gain")
        alert.informativeText = String(localized: "Enter a level in dB, from +12 down to -inf.")
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "OK"))
        let cancelButton = alert.addButton(withTitle: String(localized: "Cancel"))
        cancelButton.keyEquivalent = "\u{1b}"
        alert.window.initialFirstResponder = field

        while alert.runModal() == .alertFirstButtonReturn {
            guard let level = VolumeAutomationScale.level(parsing: field.stringValue) else {
                NSSound.beep()
                continue
            }
            beginClipEdit()
            moveVolumeAutomationPoint(of: owner, id: id, time: point.time, level: level)
            endClipEdit()
            return
        }
    }

    /// The level as the field shows it: the number alone, ready to overtype.
    private static func editableText(forLevel level: Double) -> String {
        VolumeAutomationScale.text(forLevel: level).replacingOccurrences(of: " dB", with: "")
    }
}
