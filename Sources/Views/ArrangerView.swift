import SwiftUI
import AppKit
import Combine


public struct ArrangerView: View {
    /// Zoom and track height: observed so this view follows them (see
    /// `ProjectState.timelineGeometry`).
    @EnvironmentObject var timelineGeometry: TimelineGeometry
    @ObservedObject public var projectState: ProjectState
    @ObservedObject public var audioEngine: AudioEngineManager
    /// Bookkeeping for following `timelineScrollTime` (see `ScrollFollow`).
    @State private var scrollFollow = ScrollFollow()
    /// The tracks' horizontal scroll view, which horizontal scrolls over the
    /// ruler are passed to.
    @State private var timelineScrollView = WeakScrollView()
    /// The vertical scroll view holding the tracks, scrolled to keep a point
    /// in place when the track height changes.
    @State private var trackRowsScrollView = WeakScrollView()
    /// What the scroll bar at the right edge shows of it.
    @State private var trackRowsScroll = PanelScrollPosition()
    @State private var trackRowsPointer = TrackRowsPointer()
    /// Track or folder being dragged by its header to a new place in the
    /// order, how far it has been dragged, and where the pointer is (in the
    /// header column, which lines up with the rows).
    @State private var reorderRowID: UUID?
    @State private var reorderTranslation: CGSize = .zero
    @State private var reorderPointerY: CGFloat = 0
    /// While playing or recording, how far the timeline reaches for the
    /// playhead: raised in steps as the playhead moves (so this view, which
    /// does not observe the playhead, is rebuilt only now and then) and
    /// cleared on stop, so the timeline goes back to the song's length.
    @State private var playheadExtentTime: Double = 0
    /// When stopped, a playhead left past the song's end (else 0); kept here
    /// rather than read from the engine so that a rewind narrows the
    /// timeline again (this view does not observe the playhead).
    @State private var parkedPlayheadTime: Double = 0

    /// The song's length: its clips and end flag, at least a minute. Moving
    /// the playhead (clicking the ruler, playing on) does not lengthen it.
    private func songLength() -> Double {
        let map = projectState.tempoMap
        let clipEndTime = max(
            projectState.tracks
                .flatMap { $0.clips }
                .map { $0.startTime + $0.duration }
                .max() ?? 0.0,
            projectState.tracks
                .flatMap { $0.midiClips }
                .map { map.seconds(atTick: $0.endTick) }
                .max() ?? 0.0
        )
        return max(60.0, clipEndTime + 5.0, (projectState.songEndTime ?? 0.0) + 5.0)
    }

    /// The timeline's width: the song, and while playing or recording a
    /// screen past the playhead (where auto-scroll puts the view: the ruler
    /// is offset by `timelineScrollTime` while the tracks scroll for real,
    /// and a scroll clamped at the content's end would leave the ruler
    /// drawn ahead of the tracks). When stopped it also reaches a playhead
    /// left past the song's end. Never narrower than the view, so the ruler
    /// always runs to the right edge without the song getting longer.
    private func timelineWidth(viewportWidth: CGFloat) -> CGFloat {
        let pixelsPerSecond = max(0.001, projectState.pixelsPerSecond)
        let visibleWidth = max(1.0, viewportWidth - ArrangerLayout.headerColumnWidth)
        let length = max(songLength(), parkedPlayheadTime, playheadExtentTime)
        return max(visibleWidth, CGFloat(length) * pixelsPerSecond)
    }

    /// Darkens the ruler or lanes past the song's end: the part that is
    /// only there to fill the view (or reach the playhead), not the song.
    private func pastSongShade(timelineWidth: CGFloat) -> some View {
        let songEndX = CGFloat(songLength()) * projectState.pixelsPerSecond
        return Rectangle()
            .fill(Color.black.opacity(0.28))
            .frame(width: max(0, timelineWidth - songEndX))
            .frame(maxHeight: .infinity)
            .offset(x: songEndX)
            .allowsHitTesting(false)
    }

    public init(projectState: ProjectState, audioEngine: AudioEngineManager) {
        self.projectState = projectState
        self.audioEngine = audioEngine
    }

    /// Follows [A] alone: observing the automation object would rebuild this
    /// view on every step of a dot's drag.
    @State private var isMasterLaneShown = false
    /// The master lane folded down to a track's smallest height.
    @AppStorage("arranger.masterLaneCollapsed") private var isMasterLaneCollapsed = false

    /// Height of the master lane under the tracks; 0 while it is not shown.
    private var masterLaneHeight: CGFloat {
        guard isMasterLaneShown else { return 0 }
        return isMasterLaneCollapsed ? MasterAutomationLane.collapsedHeight : MasterAutomationLane.expandedHeight
    }

    /// Scrolls the tracks' horizontal scroll view to `offset` (clamped to
    /// its content).
    private func setTrackScrollOffset(_ offset: CGFloat) {
        guard let scrollView = timelineScrollView.scrollView else { return }
        let clipView = scrollView.contentView
        let documentWidth = scrollView.documentView?.frame.width ?? 0
        let maxOffset = max(0, documentWidth - clipView.bounds.width)
        let x = min(max(0, offset), maxOffset)
        guard abs(clipView.bounds.origin.x - x) >= 0.5 else { return }
        clipView.scroll(to: NSPoint(x: x, y: clipView.bounds.origin.y))
        scrollView.reflectScrolledClipView(clipView)
    }

    // Waveform drawn inside the drag preview so the clip content stays visible while moving
    @ViewBuilder
    private func clipDragPreviewWaveform(clip: AudioClip, isStereo: Bool, color: Color, landingTrack: AudioTrack) -> some View {
        let verticalScale = projectState.waveformVerticalScale * CGFloat(pow(10.0, clip.gainDB / 20.0))
        // The plain waveform, to line up the zero crossings; the fades show
        // once it is dropped. Blank where it would lie under another clip.
        let layerSpans = ClipLayering.spans(for: projectState.layeringClips(for: landingTrack))
        let channels: [Int?] = isStereo ? [0, 1] : [nil]
        VStack(spacing: 1) {
            ForEach(channels.indices, id: \.self) { index in
                WaveformCanvas(
                    waveformCache: clip.waveformCache,
                    trackColor: color,
                    sampleRate: clip.sampleRate,
                    pixelsPerSecond: projectState.pixelsPerSecond,
                    sampleOffset: clip.sourceStartTime,
                    visibleDuration: clip.duration,
                    channelIndex: channels[index],
                    verticalScale: verticalScale,
                    hiddenRanges: ClipLayering.coveredRanges(layerSpans, clip: clip.id),
                    // Only what is on screen: zoomed in, a clip is millions
                    // of points long, and its samples are read for that part.
                    drawWindow: projectState.waveformDrawWindow,
                    timelineOrigin: clip.startTime
                )
            }
        }
    }

    /// Trackpad pinch zooms the timeline horizontally around the pointer.
    /// `location` is in the arranger's coordinates (x from its left edge).
    private func handleMagnify(_ event: NSEvent, at location: CGPoint) -> Bool {
        let anchorOffset = max(0.0, location.x - ArrangerLayout.headerColumnWidth)
        projectState.setPixelsPerSecond(
            projectState.pixelsPerSecond * (1.0 + event.magnification),
            anchorOffset: anchorOffset
        )
        return true
    }

    /// Control + wheel, or the plain wheel over the ruler, zooms the timeline
    /// horizontally around the pointer; Option + wheel changes the track height;
    /// Control + Shift + wheel changes the waveform vertical scale. `location` is in the arranger's
    /// coordinates, measured from its top-left corner. Returns true when the
    /// event was consumed.
    private func handleWheel(_ event: NSEvent, at location: CGPoint) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let isOverRuler = location.y < 32.0 && location.x >= ArrangerLayout.headerColumnWidth
        // The ruler is outside the tracks' scroll view, so horizontal
        // scrolling there (Shift + wheel, trackpad swipe) is passed to it.
        if isOverRuler,
           modifiers.isEmpty || modifiers == [.shift],
           abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) || modifiers == [.shift],
           let scrollView = timelineScrollView.scrollView {
            scrollView.scrollWheel(with: event)
            return true
        }
        if modifiers.isEmpty || modifiers == [.control] {
            let isControl = !modifiers.isEmpty
            guard isOverRuler || isControl else { return false }
            // A trackpad's glide after the fingers are lifted does not zoom.
            if isControl, !event.momentumPhase.isEmpty { return true }
            var delta = event.scrollingDeltaY
            if event.hasPreciseScrollingDeltas {
                delta /= 10.0
            }
            // Leave horizontal swipes alone.
            guard delta != 0 else { return isControl }
            projectState.setPixelsPerSecond(
                projectState.pixelsPerSecond * pow(1.1, delta),
                anchorOffset: max(0.0, location.x - ArrangerLayout.headerColumnWidth)
            )
            return true
        }
        let isControlShift = modifiers == [.control, .shift]
        guard isControlShift || modifiers == [.option] else { return false }
        if isControlShift, !event.momentumPhase.isEmpty { return true }
        // macOS turns Shift + vertical wheel into horizontal scrolling.
        var delta = abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX)
            ? event.scrollingDeltaY
            : event.scrollingDeltaX
        if event.hasPreciseScrollingDeltas {
            delta /= 10.0
        }
        guard delta != 0 else { return true }

        if modifiers == [.option] {
            // Around the pointer (the tracks start below the ruler).
            zoomTrackHeight(
                projectState.trackHeightScale + delta * 0.1,
                anchorViewportY: max(0.0, location.y - 32.0)
            )
        } else {
            let current = projectState.waveformScalePreview.target ?? projectState.waveformVerticalScale
            projectState.previewWaveformVerticalScale(current * pow(1.1, delta))
        }
        return true
    }

    /// How far the tracks are scrolled down from their top.
    private func verticalScrollOffset(_ scrollView: NSScrollView) -> CGFloat {
        let bounds = scrollView.contentView.bounds
        guard let document = scrollView.documentView else { return 0 }
        return document.isFlipped ? bounds.minY : document.frame.height - bounds.maxY
    }

    /// Scrolls the tracks down to `offset` from their top (clamped to the
    /// content).
    private func setVerticalScrollOffset(_ offset: CGFloat) {
        guard let scrollView = trackRowsScrollView.scrollView,
              let document = scrollView.documentView else { return }
        let clipView = scrollView.contentView
        let maxOffset = max(0, document.frame.height - clipView.bounds.height)
        let clamped = min(max(0, offset), maxOffset)
        let y = document.isFlipped ? clamped : document.frame.height - clipView.bounds.height - clamped
        guard abs(clipView.bounds.origin.y - y) >= 0.5 else { return }
        clipView.scroll(to: NSPoint(x: clipView.bounds.origin.x, y: y))
        scrollView.reflectScrolledClipView(clipView)
    }

    /// Sets the track height scale keeping one point of the tracks where it
    /// is on screen: the one `anchorViewportY` below the top of the visible
    /// tracks, or when nil, the middle of the current track.
    private func zoomTrackHeight(_ scale: CGFloat, anchorViewportY: CGFloat?) {
        guard let scrollView = trackRowsScrollView.scrollView else {
            projectState.setTrackHeightScale(scale)
            return
        }
        // A scroll still on its way counts as made, so steps in quick
        // succession build on one another.
        let offset = scrollFollow.requestedVerticalOffset ?? verticalScrollOffset(scrollView)
        let rows = projectState.visibleRows

        // The anchor as a row and a fraction of that row's height.
        let anchorRowID: UUID
        let fraction: CGFloat
        let viewportY: CGFloat
        if let anchorViewportY {
            let contentY = offset + anchorViewportY
            var top: CGFloat = 0
            var found: (id: UUID, fraction: CGFloat)?
            for row in rows {
                let height = projectState.rowHeight(row)
                found = (row.id, (contentY - top) / max(height, 1))
                if contentY < top + height + 1 { break }
                top += height + 1
            }
            guard let found else {
                projectState.setTrackHeightScale(scale)
                return
            }
            (anchorRowID, fraction, viewportY) = (found.id, found.fraction, anchorViewportY)
        } else {
            guard let trackID = projectState.selectedTrackId,
                  let row = rows.first(where: { $0.id == trackID }) else {
                projectState.setTrackHeightScale(scale)
                return
            }
            let height = projectState.rowHeight(row)
            (anchorRowID, fraction) = (trackID, 0.5)
            viewportY = projectState.rowTopY(for: trackID) + height * 0.5 - offset
        }

        projectState.setTrackHeightScale(scale)
        guard let row = projectState.visibleRows.first(where: { $0.id == anchorRowID }) else { return }
        let newContentY = projectState.rowTopY(for: anchorRowID) + projectState.rowHeight(row) * fraction
        let requested = max(0, newContentY - viewportY)
        scrollFollow.requestedVerticalOffset = requested
        // Taller content is laid out only later; until then the offset is
        // clamped short of the target and is applied again whenever the
        // content resizes (see `VerticalScrollObserver`).
        scrollView.window?.contentView?.layoutSubtreeIfNeeded()
        setVerticalScrollOffset(requested)
        DispatchQueue.main.async {
            guard scrollFollow.requestedVerticalOffset == requested else { return }
            scrollView.window?.contentView?.layoutSubtreeIfNeeded()
            setVerticalScrollOffset(requested)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            guard scrollFollow.requestedVerticalOffset == requested else { return }
            scrollFollow.requestedVerticalOffset = nil
        }
    }

    /// The selected MIDI clips being dragged to another track, each drawn
    /// from its own track moved by the pointer's vertical travel.
    private func midiClipDragPreviews(verticalOffset: CGFloat) -> some View {
        let map = projectState.tempoMap
        let pps = projectState.pixelsPerSecond
        let items = projectState.visibleTracks.flatMap { track in
            track.midiClips.filter { track.selectedMIDIClipIDs.contains($0.id) }.map { (clip: $0, track: track) }
        }
        return ZStack(alignment: .topLeading) {
            ForEach(items, id: \.clip.id) { item in
                let x = CGFloat(map.seconds(atTick: item.clip.startTick)) * pps
                let width = max(4.0, CGFloat(map.seconds(atTick: item.clip.endTick)) * pps - x)
                let height = max(20.0, rowHeight(item.track) - 4.0)
                MIDIClipDragImage(clip: item.clip, color: item.track.color, tempoMap: map)
                    .frame(width: width, height: height)
                    .position(
                        x: x + width / 2.0,
                        y: projectState.trackTopY(for: item.track.id) + 2.0 + verticalOffset + height / 2.0
                    )
            }
        }
        .allowsHitTesting(false)
    }

    /// The dragged clips, each drawn from its own track moved by the
    /// pointer's vertical travel, so the selection moves as one block.
    private func clipDragPreviews(_ preview: ClipDragPreview) -> some View {
        let tracks = projectState.visibleTracks
        let items: [(clip: AudioClip, track: AudioTrack, landing: AudioTrack)] = tracks.indices.flatMap { index in
            let track = tracks[index]
            let landingIndex = index + preview.trackDelta
            let landing = tracks.indices.contains(landingIndex) ? tracks[landingIndex] : track
            return track.clips
                .filter { preview.clipIDs.contains($0.id) }
                .map { (clip: $0, track: track, landing: landing) }
        }
        return ZStack(alignment: .topLeading) {
            ForEach(items, id: \.clip.id) { item in
                let width = max(4.0, CGFloat(item.clip.duration) * projectState.pixelsPerSecond)
                let height = max(20.0, rowHeight(item.track) - 4.0)
                let isStereo = item.track.channelMode == .stereo
                RoundedRectangle(cornerRadius: 3)
                    .fill(item.track.color.opacity(0.18))
                    .frame(width: width, height: height)
                    .overlay {
                        clipDragPreviewWaveform(
                            clip: item.clip,
                            isStereo: isStereo,
                            color: item.track.color,
                            landingTrack: item.landing
                        )
                        .opacity(item.clip.isMuted ? 0.35 : 0.85)
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                    }
                    .overlay(
                        RoundedRectangle(cornerRadius: 3)
                            .stroke(
                                item.track.color.opacity(0.95),
                                style: StrokeStyle(lineWidth: 2, dash: [6, 3])
                            )
                    )
                    .position(
                        x: CGFloat(item.clip.startTime) * projectState.pixelsPerSecond + width / 2.0,
                        y: projectState.trackTopY(for: item.track.id) + 2.0 + preview.verticalOffset + height / 2.0
                    )
            }
        }
        .allowsHitTesting(false)
    }

    private func rowHeight(_ track: AudioTrack) -> CGFloat {
        TrackHeaderView.rowHeight(for: track, scale: projectState.trackHeightScale)
    }

    /// Rows that move with the current header drag: the dragged track, or the
    /// dragged folder with its tracks.
    private func reorderMovingIDs() -> Set<UUID> {
        guard let draggedID = reorderRowID else { return [] }
        guard let folder = projectState.folder(withID: draggedID) else {
            // A track takes its takes along.
            return Set([draggedID] + projectState.tracks.filter { $0.parentTrackID == draggedID }.map(\.id))
        }
        return Set([draggedID] + projectState.tracks(in: folder).map(\.id))
    }

    /// Where the dragged track or folder would land if dropped now: at the
    /// gap between the rows nearest the pointer, or into a closed folder
    /// when a track is held over that folder's header.
    ///
    /// Below the last track of a folder (or below an empty folder's header)
    /// a track could go either inside the folder or after it: inside while
    /// the pointer is still over that last row, outside once it is over the
    /// row below.
    private func reorderDropTarget() -> RowDropTarget? {
        guard let draggedID = reorderRowID else { return nil }
        let moving = reorderMovingIDs()
        var others: [(row: ArrangerRow, top: CGFloat, height: CGFloat)] = []
        var y: CGFloat = 0
        for row in projectState.visibleRows {
            let height = projectState.rowHeight(row)
            if !moving.contains(row.id) {
                others.append((row, y, height))
            }
            y += height + 1
        }
        let pointerY = reorderPointerY
        let draggedTrack = projectState.tracks.first { $0.id == draggedID }

        if draggedTrack != nil {
            for entry in others {
                guard let folder = entry.row.folder, !folder.isOpen,
                      pointerY >= entry.top + entry.height * 0.25,
                      pointerY <= entry.top + entry.height * 0.75 else { continue }
                let index = others.firstIndex { $0.row.id == folder.id }! + 1
                return RowDropTarget(
                    beforeRowID: others.indices.contains(index) ? others[index].row.id : nil,
                    folderID: folder.id,
                    lineY: entry.top,
                    isIndented: false,
                    closedFolderID: folder.id
                )
            }
        }

        var best: (target: RowDropTarget, distance: CGFloat)?
        for gap in 0...others.count {
            let above = gap > 0 ? others[gap - 1].row : nil
            let below = gap < others.count ? others[gap] : nil
            // Nothing goes between a track and its takes.
            if below?.row.track?.kind == .take { continue }
            let lineY = below.map { $0.top - 0.5 }
                ?? others.last.map { $0.top + $0.height + 0.5 }
                ?? 0
            var folderID: UUID?
            if draggedTrack != nil {
                if let belowFolderID = below?.row.track?.folderID {
                    folderID = belowFolderID
                } else {
                    // Right below an open folder's header or its last track.
                    let edgeFolderID: UUID? = above?.folder.flatMap { $0.isOpen ? $0.id : nil }
                        ?? above?.track?.folderID
                    if let edgeFolderID, pointerY < lineY {
                        folderID = edgeFolderID
                    }
                }
            } else if let below, below.row.track?.folderID != nil {
                // A folder lands only above a folder or a track out of any
                // folder, since folders do not nest.
                continue
            }
            let target = RowDropTarget(
                beforeRowID: below?.row.id,
                folderID: folderID,
                lineY: lineY,
                isIndented: folderID != nil,
                closedFolderID: nil
            )
            let distance = abs(pointerY - lineY)
            if best == nil || distance < best!.distance {
                best = (target, distance)
            }
        }
        return best?.target
    }

    /// The line (or closed folder outline) showing where a dragged header
    /// will land; indented when a track will go into a folder.
    private func dropIndicator(_ target: RowDropTarget) -> some View {
        let x = target.isIndented ? ArrangerLayout.folderIndent : 0
        return Group {
            if target.closedFolderID != nil {
                RoundedRectangle(cornerRadius: 3)
                    .stroke(Color.white.opacity(0.9), lineWidth: 2)
                    .frame(width: ArrangerLayout.headerWidth, height: TrackFolder.rowHeight)
                    .offset(y: target.lineY)
            } else {
                Capsule()
                    .fill(Color.white)
                    .frame(width: ArrangerLayout.headerWidth, height: 3)
                    .offset(x: x, y: target.lineY - 1.5)
            }
        }
        .allowsHitTesting(false)
    }

    /// Dragging a track or folder header moves it in the order; a folder
    /// takes its tracks along. Buttons, menus and the resize strip on the
    /// header keep their own gestures.
    private func reorderGesture(for row: ArrangerRow) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named("trackHeaderColumn"))
            .onChanged { value in
                if reorderRowID == nil {
                    reorderRowID = row.id
                    // A folder never becomes the current track.
                    if let track = row.track {
                        projectState.selectedTrackId = track.id
                    }
                }
                guard reorderRowID == row.id else { return }
                reorderTranslation = value.translation
                reorderPointerY = value.location.y
            }
            .onEnded { _ in
                guard reorderRowID == row.id else { return }
                var target = reorderDropTarget()
                if let track = row.track, let place = target,
                   !projectState.confirmMove(of: track, to: place.folderID) {
                    target = nil
                }
                withAnimation(.easeOut(duration: 0.18)) {
                    if let target {
                        switch row {
                        case .track(let track):
                            projectState.moveTrack(
                                id: track.id,
                                beforeRowID: target.beforeRowID,
                                folderID: target.folderID
                            )
                        case .folder(let folder):
                            projectState.moveFolder(id: folder.id, beforeRowID: target.beforeRowID)
                        }
                    }
                    reorderRowID = nil
                    reorderTranslation = .zero
                }
            }
    }

    /// Right-click menu of a track or folder header. A track becomes the
    /// current one (a folder never does). Additions go above the clicked row,
    /// or for a folder, a track goes in as its first; a track inside a folder
    /// offers no folder, since folders do not nest.
    private func headerMenu(for row: ArrangerRow) -> NSMenu {
        if let track = row.track {
            projectState.selectedTrackId = track.id
        }
        let menu = NSMenu()
        if let take = row.track, let parent = projectState.parentTrack(ofTake: take) {
            menu.autoenablesItems = false
            menu.addItem(ClosureMenuItem(String(localized: "Add Take"), symbol: "plus.rectangle", enabled: projectState.canAddTake(to: parent)) {
                projectState.addTake(to: parent)
            })
            menu.addItem(ClosureMenuItem(String(localized: "Delete Take"), symbol: "trash", enabled: projectState.canDeleteTake(take)) {
                projectState.confirmDeleteTake(take)
            })
            return menu
        }
        menu.addItem(ClosureMenuItem(String(localized: "Add Audio Track"), symbol: "plus.rectangle", enabled: true) {
            projectState.addTrack(above: row.id)
        })
        let instrumentItem = NSMenuItem(title: String(localized: "Add Instrument Track"), action: nil, keyEquivalent: "")
        instrumentItem.image = NSImage(systemSymbolName: "pianokeys", accessibilityDescription: nil)
        let instruments = projectState.pluginManager.availableInstruments
        if projectState.canChangeInstrument && !instruments.isEmpty {
            let submenu = NSMenu()
            for instrument in instruments {
                submenu.addItem(ClosureMenuItem(instrument.name, symbol: nil, enabled: true) {
                    projectState.addInstrumentTrack(instrument, above: row.id)
                })
            }
            instrumentItem.submenu = submenu
        } else {
            instrumentItem.isEnabled = false
        }
        menu.addItem(instrumentItem)
        if row.track?.folderID == nil {
            menu.addItem(ClosureMenuItem(String(localized: "Add Folder"), symbol: "folder.badge.plus", enabled: true) {
                projectState.addFolder(above: row.id)
            })
        }
        menu.addItem(.separator())
        switch row {
        case .track(let track):
            menu.addItem(ClosureMenuItem(String(localized: "Duplicate Track"), symbol: "plus.square.on.square", enabled: projectState.canDuplicateRows) {
                projectState.duplicateTrack(id: track.id)
            })
            if track.hasTakes {
                menu.addItem(ClosureMenuItem(String(localized: "Duplicate Track Without Takes"), symbol: "plus.square", enabled: projectState.canDuplicateRows) {
                    projectState.duplicateTrack(id: track.id, withoutTakes: true)
                })
            }
        case .folder(let folder):
            menu.addItem(ClosureMenuItem(String(localized: "Duplicate Folder"), symbol: "plus.square.on.square", enabled: projectState.canDuplicateRows) {
                projectState.duplicateFolder(id: folder.id)
            })
            if !projectState.tracksWithTakes(in: folder).isEmpty {
                menu.addItem(ClosureMenuItem(String(localized: "Duplicate Folder Without Takes"), symbol: "plus.square", enabled: projectState.canDuplicateRows) {
                    projectState.duplicateFolder(id: folder.id, withoutTakes: true)
                })
            }
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(String(localized: "Show in Mixer"), symbol: "slider.vertical.3", enabled: true) {
            projectState.mixerScrollRequests.send(row.id)
        })
        return menu
    }

    private func reorderLift(for row: ArrangerRow, moving: Set<UUID>, color: Color) -> ReorderLift {
        let isMoving = moving.contains(row.id)
        return ReorderLift(
            isDragged: isMoving,
            offset: isMoving ? reorderTranslation.height : 0,
            color: color
        )
    }

    /// Scrolls the tracks to a new `timelineScrollTime`, unless the change
    /// came from the tracks' own scrolling.
    private func followScrollTime(_ time: Double, proxy horizontalProxy: ScrollViewProxy) {
        let requested = CGFloat(time) * projectState.pixelsPerSecond
        // Nothing to do when the tracks are already there (the change came
        // from their own scrolling). Compared in points, not as a time: after
        // a zoom the same time is a different offset.
        if let clipView = timelineScrollView.scrollView?.contentView {
            guard abs(clipView.bounds.origin.x - requested) >= 0.5 else { return }
        } else {
            guard time != scrollFollow.scrolledTime else { return }
        }
        scrollFollow.requestedOffset = requested
        guard timelineScrollView.scrollView != nil else {
            withAnimation(nil) {
                horizontalProxy.scrollTo(
                    "savedScrollPosition-\(projectState.scrollRestoreRevision)",
                    anchor: .leading
                )
            }
            Task { @MainActor in
                await Task.yield()
                await Task.yield()
                if scrollFollow.requestedOffset == requested {
                    scrollFollow.requestedOffset = nil
                }
            }
            return
        }
        // Scroll the clip view itself: `scrollTo`
        // finds its target in the layout of the
        // moment, which right after a stop and
        // rewind can still be the old one (the
        // timeline width follows the playhead),
        // leaving the view where it was.
        setTrackScrollOffset(requested)
        DispatchQueue.main.async {
            guard scrollFollow.requestedOffset == requested else { return }
            // Again once the new width is laid
            // out, which may have clamped it.
            timelineScrollView.scrollView?.window?.contentView?.layoutSubtreeIfNeeded()
            setTrackScrollOffset(requested)
        }
        // After a zoom the content may widen only some layout passes later;
        // until then the offset is clamped short of the target, and it is
        // applied again whenever the content resizes (see
        // `ScrollOffsetObserver`). If it is still not reached after this
        // wait, the ruler takes the tracks' real position instead, so the
        // two never stay apart.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            guard scrollFollow.requestedOffset == requested else { return }
            scrollFollow.requestedOffset = nil
            guard let clipView = timelineScrollView.scrollView?.contentView else { return }
            let offset = clipView.bounds.origin.x
            guard abs(offset - requested) >= 1.0 else { return }
            let actualTime = max(0.0, Double(offset / projectState.pixelsPerSecond))
            scrollFollow.scrolledTime = actualTime
            projectState.timelineScrollTime = actualTime
        }
    }

    public var body: some View {
        HStack(spacing: 0) {
            timeline
            // Beside the rows only: the ruler, the chord track and the master
            // lane do not scroll with them.
            PanelVerticalScrollBar(
                position: trackRowsScroll,
                top: 32 + (projectState.showsTempoTrack ? TempoTrackLane.height : 0)
                    + (projectState.visibleChordTrack == nil ? 0 : ChordTrack.laneHeight),
                bottom: PanelScrollBar.height + masterLaneHeight
            )
        }
    }

    /// Tells the scroll bar at the right edge where the rows are.
    private func reportVerticalScroll() {
        guard let scrollView = trackRowsScrollView.scrollView,
              let document = scrollView.documentView else { return }
        let page = scrollView.contentView.bounds.height
        trackRowsScroll.report(
            offset: Double(verticalScrollOffset(scrollView)),
            maximum: Double(document.frame.height - page),
            page: Double(page)
        )
    }

    private var timeline: some View {
        GeometryReader { viewport in
            let timelineWidth = timelineWidth(viewportWidth: viewport.size.width)
            // Worked out once per update; a closed folder's tracks are not
            // drawn at all.
            let visibleRows = projectState.visibleRows
            let movingIDs = reorderMovingIDs()
            let dropTarget = reorderDropTarget()
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    HStack {
                        Text("TRACKS (\(projectState.tracks.filter { !$0.kind.isMixerOnly && $0.kind != .take }.count))")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(.white.opacity(0.6))
                        Spacer()
                        Menu {
                            Button("Add Audio Track") { projectState.addTrack() }
                            Menu("Add Instrument Track") {
                                ForEach(projectState.pluginManager.availableInstruments) { instrument in
                                    Button(instrument.name) { projectState.addInstrumentTrack(instrument) }
                                }
                            }
                            .disabled(!projectState.canChangeInstrument)
                            Button("Add Folder") { projectState.addFolder() }
                            Divider()
                            // One per project.
                            Button(projectState.showsChordTrack ? "Hide Chord Track" : "Show Chord Track") {
                                projectState.showsChordTrack ? projectState.hideChordTrack() : projectState.showChordTrack()
                            }
                            Button(projectState.showsTempoTrack ? "Hide Tempo Track" : "Show Tempo Track") {
                                projectState.showsTempoTrack.toggle()
                            }
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundColor(.white)
                                .frame(width: 22, height: 20)
                                .background(Color.white.opacity(0.12))
                                .cornerRadius(4)
                        }
                        .menuStyle(BorderlessButtonMenuStyle())
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help("Add Track or Folder")
                    }
                    .padding(.horizontal, 10)
                    .frame(width: ArrangerLayout.headerColumnWidth, height: 32)
                    .background(Color(red: 0.15, green: 0.16, blue: 0.18))
                    .zIndex(1)

                    TimelineRulerView(
                        audioEngine: audioEngine,
                        projectState: projectState,
                        width: timelineWidth
                    )
                    .overlay(alignment: .topLeading) {
                        pastSongShade(timelineWidth: timelineWidth)
                    }
                    .modifier(TimelineScrollOffset(
                        scroll: projectState.timelineScroll,
                        pixelsPerSecond: projectState.pixelsPerSecond
                    ))
                    .frame(width: max(0, viewport.size.width - ArrangerLayout.headerColumnWidth), height: 32, alignment: .leading)
                    .clipped()
                }

                // Under the ruler, outside the vertical scroll: always in view.
                if projectState.showsTempoTrack {
                    TempoTrackLane(
                        scroll: projectState.timelineScroll,
                        projectState: projectState,
                        clock: audioEngine.transportClock,
                        playheadColor: PlayheadBall.color(for: audioEngine),
                        timelineWidth: timelineWidth,
                        laneWidth: max(0, viewport.size.width - ArrangerLayout.headerColumnWidth),
                        pixelsPerSecond: projectState.pixelsPerSecond,
                        tempoMap: audioEngine.tempoMap,
                        snapToGrid: projectState.snapToGrid
                    )
                }
                if let chordTrack = projectState.visibleChordTrack {
                    ChordTrackLane(
                        chordTrack: chordTrack,
                        scroll: projectState.timelineScroll,
                        projectState: projectState,
                        clock: audioEngine.transportClock,
                        playheadColor: PlayheadBall.color(for: audioEngine),
                        timelineWidth: timelineWidth,
                        laneWidth: max(0, viewport.size.width - ArrangerLayout.headerColumnWidth),
                        pixelsPerSecond: projectState.pixelsPerSecond,
                        tempoMap: audioEngine.tempoMap,
                        snapToGrid: projectState.snapToGrid
                    )
                }

                ScrollView(.vertical, showsIndicators: false) {
                HStack(alignment: .top, spacing: 0) {
                    VStack(spacing: 0) {
                        VStack(alignment: .leading, spacing: 1) {
                            ForEach(visibleRows) { row in
                                switch row {
                                case .track(let take) where take.kind == .take:
                                    let folder = projectState.folder(withID: take.folderID)
                                    TakeHeaderView(
                                        take: take,
                                        projectState: projectState,
                                        isTransportRunning: audioEngine.isPlaying || audioEngine.isRecording,
                                        isRecording: audioEngine.isRecording
                                    )
                                    .background(LaneMenuMonitor { _ in headerMenu(for: row) })
                                    .modifier(reorderLift(for: row, moving: movingIDs, color: take.color))
                                    .padding(.leading, ArrangerLayout.folderIndent * (folder == nil ? 1 : 2))
                                    .background(alignment: .leading) {
                                        if let folder {
                                            FolderIndentGuide(folder: folder)
                                                .offset(y: movingIDs.contains(take.id) ? reorderTranslation.height : 0)
                                        }
                                    }
                                case .track(let track):
                                    let folder = projectState.folder(withID: track.folderID)
                                    TrackHeaderView(
                                        track: track,
                                        projectState: projectState,
                                        isRecording: audioEngine.isRecording
                                    )
                                    // TrackHeaderView sets its own size: it observes
                                    // the track, so its height follows a resize drag
                                    // that this view would not see.
                                    .gesture(reorderGesture(for: row))
                                    .background(LaneMenuMonitor { _ in headerMenu(for: row) })
                                    .modifier(reorderLift(for: row, moving: movingIDs, color: track.color))
                                    .padding(.leading, folder == nil ? 0 : ArrangerLayout.folderIndent)
                                    .background(alignment: .leading) {
                                        if let folder {
                                            FolderIndentGuide(folder: folder)
                                                .offset(y: movingIDs.contains(track.id) ? reorderTranslation.height : 0)
                                        }
                                    }
                                case .folder(let folder):
                                    FolderHeaderView(folder: folder, projectState: projectState)
                                        .gesture(reorderGesture(for: row))
                                        .background(LaneMenuMonitor { _ in headerMenu(for: row) })
                                        .modifier(reorderLift(for: row, moving: movingIDs, color: folder.color))
                                }
                            }
                        }
                        .frame(width: ArrangerLayout.headerColumnWidth, alignment: .topLeading)
                        .overlay(alignment: .topLeading) {
                            if let target = dropTarget {
                                dropIndicator(target)
                            }
                        }
                        .coordinateSpace(name: "trackHeaderColumn")
                    }
                    .frame(width: ArrangerLayout.headerColumnWidth, alignment: .top)
                    .background(Color(red: 0.12, green: 0.13, blue: 0.15))

                    ScrollViewReader { horizontalProxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            VStack(alignment: .leading, spacing: 0) {
                                ZStack(alignment: .topLeading) {
                                    VStack(alignment: .leading, spacing: 1) {
                                        ForEach(visibleRows) { row in
                                            switch row {
                                            case .track(let track):
                                                WaveformLaneView(
                                                    track: track,
                                                    projectState: projectState,
                                                    timelineWidth: timelineWidth
                                                )
                                                .modifier(reorderLift(for: row, moving: movingIDs, color: track.color))
                                            case .folder(let folder):
                                                FolderLaneView(timelineWidth: timelineWidth)
                                                    .modifier(reorderLift(for: row, moving: movingIDs, color: folder.color))
                                            }
                                        }
                                    }
                                    .overlay(alignment: .topLeading) {
                                        pastSongShade(timelineWidth: timelineWidth)
                                    }

                                    if let selection = projectState.timeSelection {
                                        TimeSelectionHighlight(selection: selection, projectState: projectState)
                                    }

                                    if let marquee = projectState.marqueeRect {
                                        Rectangle()
                                            .fill(Color.white.opacity(0.08))
                                            .overlay(
                                                Rectangle()
                                                    .stroke(Color.white.opacity(0.8), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                                            )
                                            .frame(width: marquee.width, height: marquee.height)
                                            .offset(x: marquee.minX, y: marquee.minY)
                                            .allowsHitTesting(false)
                                    }

                                    if let preview = projectState.clipDragPreview {
                                        clipDragPreviews(preview)
                                    }
                                    if projectState.midiDragVerticalOffset != 0 {
                                        midiClipDragPreviews(verticalOffset: projectState.midiDragVerticalOffset)
                                    }

                                    let playheadX = CGFloat(audioEngine.currentTime) * projectState.pixelsPerSecond
                                    let totalHeight = visibleRows.reduce(CGFloat.zero) { height, row in
                                        height + projectState.rowHeight(row)
                                    } + CGFloat(max(0, visibleRows.count - 1))

                                    HStack(spacing: 0) {
                                        Color.clear
                                            .frame(width: max(0.0, CGFloat(projectState.timelineScrollTime) * projectState.pixelsPerSecond), height: 1)
                                        Color.clear
                                            .frame(width: 1, height: 1)
                                            .id("savedScrollPosition-\(projectState.scrollRestoreRevision)")
                                    }

                                    HStack(spacing: 0) {
                                        Color.clear
                                            .frame(width: max(0, playheadX), height: 1)
                                        Color.clear
                                            .frame(width: 1, height: 1)
                                            .id("playhead")
                                    }
                                    .frame(maxWidth: timelineWidth, alignment: .leading)

                                    // The ball on top of this line is drawn in the ruler.
                                    PlayheadLine(
                                        clock: audioEngine.transportClock,
                                        color: PlayheadBall.color(for: audioEngine),
                                        pixelsPerSecond: projectState.pixelsPerSecond,
                                        height: max(300, totalHeight)
                                    )
                                }
                                // Read from AppKit: a SwiftUI geometry
                                // preference is not updated while the user
                                // scrolls with the wheel or trackpad.
                                .background(ScrollOffsetObserver(scrollView: timelineScrollView, onContentResize: {
                                    // A scroll clamped by the old width
                                    // goes on to its target.
                                    if let requested = scrollFollow.requestedOffset {
                                        setTrackScrollOffset(requested)
                                    }
                                }) { offset in
                                    if projectState.timelineScroll.trackOffset != offset {
                                        projectState.timelineScroll.trackOffset = offset
                                    }
                                    guard !projectState.isRestoringScrollPosition else { return }
                                    if let requested = scrollFollow.requestedOffset {
                                        guard abs(offset - requested) < 1.0 else { return }
                                        scrollFollow.requestedOffset = nil
                                    }
                                    let time = max(
                                        0.0,
                                        Double(offset / projectState.pixelsPerSecond)
                                    )
                                    scrollFollow.scrolledTime = time
                                    projectState.timelineScrollTime = time
                                })
                                // Called right after the value changes, before
                                // anything is drawn, so the tracks move in the
                                // same frame as the ruler; and not observed, so
                                // scrolling does not rebuild this whole view.
                                .onAppear {
                                    projectState.timelineScroll.onChange = { time in
                                        followScrollTime(time, proxy: horizontalProxy)
                                    }
                                    projectState.timelineViewportWidth = max(1.0, viewport.size.width - ArrangerLayout.headerColumnWidth)
                                    projectState.refreshDrawWindow(force: true)
                                }
                                .onChange(of: viewport.size.width) { width in
                                    projectState.timelineViewportWidth = max(1.0, width - ArrangerLayout.headerColumnWidth)
                                }
                                // Received, not observed: the playhead moves 60
                                // times a second and this view stays as it is.
                                .onReceive(audioEngine.transportClock.$time) { time in
                                    let visibleWidth = max(1.0, viewport.size.width - ArrangerLayout.headerColumnWidth)
                                    let visibleDuration = max(
                                        1.0,
                                        Double(visibleWidth) / Double(projectState.pixelsPerSecond)
                                    )
                                    guard audioEngine.isPlaying || audioEngine.isRecording else {
                                        let parked = time > songLength() ? time : 0.0
                                        if parked != parkedPlayheadTime { parkedPlayheadTime = parked }
                                        return
                                    }
                                    // Only while the transport runs; cleared
                                    // on stop (see `playheadExtentTime`).
                                    if time + visibleDuration + 5.0 > playheadExtentTime {
                                        playheadExtentTime = time + visibleDuration + 30.0
                                    }
                                    guard projectState.autoScrollEnabled else { return }
                                    let rightMarginTime = visibleDuration * 0.1
                                    let scrollTriggerTime = projectState.timelineScrollTime + visibleDuration - rightMarginTime
                                    if time >= scrollTriggerTime {
                                        // Keep the ruler, waveform, and bottom
                                        // scrollbar driven by the same offset.
                                        // The track view follows through the
                                        // timelineScrollTime change above.
                                        projectState.timelineScrollTime = max(
                                            0.0,
                                            time - rightMarginTime
                                        )
                                    }
                                }
                                // On stop the timeline goes back to the
                                // song (and a playhead left past its end).
                                .onChange(of: audioEngine.isPlaying || audioEngine.isRecording) { running in
                                    guard !running else { return }
                                    let time = audioEngine.currentTime
                                    parkedPlayheadTime = time > songLength() ? time : 0.0
                                    playheadExtentTime = 0
                                }
                                .onChange(of: projectState.scrollRestoreRevision) { _ in
                                    Task { @MainActor in
                                        await Task.yield()
                                        withAnimation(nil) {
                                            horizontalProxy.scrollTo(
                                                "savedScrollPosition-\(projectState.scrollRestoreRevision)",
                                                anchor: .leading
                                            )
                                        }
                                        await Task.yield()
                                        projectState.isRestoringScrollPosition = false
                                    }
                                }
                                .onAppear {
                                    Task { @MainActor in
                                        withAnimation(nil) {
                                            horizontalProxy.scrollTo(
                                                projectState.timelineScrollTime > 0.0
                                                    ? "savedScrollPosition-\(projectState.scrollRestoreRevision)"
                                                    : "playhead",
                                                anchor: .leading
                                            )
                                        }
                                    }
                                }
                                // Track geometry, the marquee and the time
                                // selection are all measured in this space.
                                .coordinateSpace(name: "timelineScroll")
                            }
                            .frame(width: max(timelineWidth, viewport.size.width - ArrangerLayout.headerColumnWidth), alignment: .leading)
                            // Down to the bottom of the visible area (less the
                            // ruler and scroll bar rows), so a lane dragged
                            // below the last track is not clipped away.
                            .frame(
                                minHeight: max(0, viewport.size.height - 52 - masterLaneHeight - (projectState.visibleChordTrack == nil ? 0 : ChordTrack.laneHeight)
                                    - (projectState.showsTempoTrack ? TempoTrackLane.height : 0)),
                                alignment: .topLeading
                            )
                        }
                        .background(Color(red: 0.08, green: 0.09, blue: 0.11))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .onHover { trackRowsPointer.isInside = $0 }
                .environment(\.trackRowsPointer, trackRowsPointer)
                .background(VerticalScrollObserver(scrollView: trackRowsScrollView, onContentResize: {
                    if let requested = scrollFollow.requestedVerticalOffset {
                        setVerticalScrollOffset(requested)
                    }
                }, onChange: reportVerticalScroll))
                .onAppear {
                    trackRowsScroll.scroll = { offset in
                        scrollFollow.requestedVerticalOffset = nil
                        setVerticalScrollOffset(CGFloat(offset))
                    }
                    projectState.trackHeightZoomAroundCurrentTrack = { scale in
                        zoomTrackHeight(scale, anchorViewportY: nil)
                    }
                }
            }
            .background(Color(red: 0.08, green: 0.09, blue: 0.11))

            if isMasterLaneShown {
                MasterAutomationLane(
                    automation: audioEngine.masterAutomation,
                    projectState: projectState,
                    clock: audioEngine.transportClock,
                    playheadColor: PlayheadBall.color(for: audioEngine),
                    timelineWidth: timelineWidth,
                    laneWidth: max(0, viewport.size.width - ArrangerLayout.headerColumnWidth),
                    isCollapsed: $isMasterLaneCollapsed
                )
            }

            TimelineScrollBar(
                scroll: projectState.timelineScroll,
                projectState: projectState,
                duration: Double(timelineWidth / projectState.pixelsPerSecond),
                visibleDuration: Double(max(1.0, (viewport.size.width - ArrangerLayout.headerColumnWidth) / projectState.pixelsPerSecond))
            )
            .padding(.leading, ArrangerLayout.headerColumnWidth)
            .frame(height: PanelScrollBar.height)
            .background(Color(red: 0.12, green: 0.13, blue: 0.15))

                }
                // Covers the ruler row as well as the tracks, so the ruler
                // wheel zoom can see events there.
                .background(ArrangerWheelMonitor(onWheel: handleWheel, onMagnify: handleMagnify))
                .onReceive(audioEngine.masterAutomation.$isVolumeAutomationEnabled) { isOn in
                    if isOn != isMasterLaneShown { isMasterLaneShown = isOn }
                }
            }
        }
    }

/// Lifts the row of a track dragged to a new place in the order above the
/// others, and moves each row by its offset during the drag.
private struct ReorderLift: ViewModifier {
    let isDragged: Bool
    let offset: CGFloat
    let color: Color

    func body(content: Content) -> some View {
        content
            .overlay(
                Rectangle()
                    .stroke(color.opacity(isDragged ? 0.9 : 0), lineWidth: 2)
                    .allowsHitTesting(false)
            )
            // Only while dragged, so the lanes don't pay for a shadow pass.
            .background {
                if isDragged {
                    Rectangle()
                        .fill(Color.black)
                        .shadow(color: .black.opacity(0.7), radius: 8, y: 3)
                }
            }
            .offset(y: offset)
            // The dragged row tracks the pointer; the others glide aside.
            .animation(isDragged ? nil : .easeInOut(duration: 0.15), value: offset)
            .zIndex(isDragged ? 1 : 0)
    }
}

/// Where a header dragged in the track list would land.
private struct RowDropTarget {
    /// Row it goes in front of; nil for the end of the list.
    let beforeRowID: UUID?
    /// Folder a dragged track goes into; nil for out of any folder.
    let folderID: UUID?
    /// Height of the drop line, in the header column.
    let lineY: CGFloat
    let isIndented: Bool
    /// Closed folder a track is held over, to go in at its end.
    let closedFolderID: UUID?
}

/// A thin line in the folder's colour beside the tracks indented under it.
private struct FolderIndentGuide: View {
    @ObservedObject var folder: TrackFolder

    var body: some View {
        Rectangle()
            .fill(folder.color.opacity(0.6))
            .frame(width: 2)
            .padding(.leading, ArrangerLayout.folderIndent / 2 - 1)
            .allowsHitTesting(false)
    }
}

/// A folder's lane: empty, with the same edges as a track's lane. It takes
/// no clicks or drops.
private struct FolderLaneView: View {
    let timelineWidth: CGFloat

    var body: some View {
        Rectangle()
            .fill(Color(red: 0.10, green: 0.11, blue: 0.13))
            .frame(width: timelineWidth, height: TrackFolder.rowHeight)
            .contentShape(Rectangle())
            .onTapGesture {}
    }
}

/// Background, ticks and labels of the ruler. Its own view so that pointer
/// tracking in the ruler (for the flag menu) does not redraw it.
private struct RulerTicks: View {
    /// Zoom and track height: observed so this view follows them (see
    /// `ProjectState.timelineGeometry`).
    @EnvironmentObject var timelineGeometry: TimelineGeometry
    @EnvironmentObject var waveformDrawWindow: DrawWindowState
    @ObservedObject var audioEngine: AudioEngineManager
    @ObservedObject var projectState: ProjectState

    var body: some View {
            Canvas { context, size in
            let pps = projectState.pixelsPerSecond

            // Background
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(red: 0.14, green: 0.15, blue: 0.17)))

            // Bottom border
            var border = Path()
            border.move(to: CGPoint(x: 0, y: size.height))
            border.addLine(to: CGPoint(x: size.width, y: size.height))
            context.stroke(border, with: .color(Color.white.opacity(0.1)), lineWidth: 1)

            let map = audioEngine.tempoMap
            let interval = pps > 120 ? 1.0 : (pps > 40 ? 5.0 : 10.0)

            // Only around the visible part: the whole width can be hours.
            // The draw window follows a zoom only once it is over, so it is
            // widened to the zoom of now.
            let window = waveformDrawWindow.range
            let middle = window.lowerBound / 2 + window.upperBound / 2
            let reach = 3 * Double(max(1, projectState.timelineViewportWidth) / max(0.001, pps))
            let start = min(window.lowerBound, middle - reach)
            let endX = min(size.width, CGFloat(max(window.upperBound, middle + reach)) * pps)
            var beat = map.beat(atOrAfterTick: map.barStart(atTick: map.tick(atSeconds: start)))
            var time = projectState.showsBeats
                ? map.seconds(atTick: beat.tick)
                : max(0, (start / interval).rounded(.down) * interval)
            var barLabelMaxX: CGFloat = -.greatestFiniteMagnitude
            while CGFloat(time) * pps < endX {
                let x = CGFloat(time * Double(pps))
                let isBarStart = projectState.showsBeats && beat.isBarStart

                if isBarStart {
                    let barWidth = CGFloat(map.seconds(atTick: beat.tick + beat.meter.ticksPerBar)) * pps - x
                    let barRect = CGRect(x: x, y: 0, width: barWidth, height: size.height)
                    context.fill(
                        Path(barRect),
                        with: .color(Color.orange.opacity(beat.bar % 2 == 0 ? 0.055 : 0.025))
                    )
                }

                // Major tick
                var tick = Path()
                tick.move(to: CGPoint(x: x, y: isBarStart ? size.height - 20 : size.height - 10))
                tick.addLine(to: CGPoint(x: x, y: size.height))
                context.stroke(
                    tick,
                    with: .color(isBarStart ? Color.orange.opacity(0.95) : Color.white.opacity(0.35)),
                    lineWidth: isBarStart ? 2 : 1
                )

                // Time label: mm:ss
                let timeStr: String
                if projectState.showsBeats {
                    timeStr = isBarStart ? "\(beat.bar + 1)" : "\(beat.beat + 1)"
                } else {
                    let minutes = Int(time) / 60
                    let seconds = Int(time) % 60
                    timeStr = String(format: "%02d:%02d", minutes, seconds)
                }
                let text = Text(timeStr)
                    .font(.system(size: isBarStart ? 12 : 8, weight: isBarStart ? .black : .bold))
                    .foregroundColor(isBarStart ? Color.orange : Color.white.opacity(0.6))
                let resolved = context.resolve(text)
                if projectState.showsBeats && !isBarStart {
                    // Beat numbers sit right above their tick, so they stay
                    // on it at any zoom; at 25 px/s or less (the zoom value
                    // in the transport bar) they would crowd, so none. One
                    // that would touch the bar number is left out too.
                    let halfWidth = resolved.measure(in: size).width / 2
                    if Int(pps) > 25, x - halfWidth > barLabelMaxX + 2 {
                        context.draw(resolved, at: CGPoint(x: x, y: size.height - 16))
                    }
                } else {
                    let center = CGPoint(x: x + 16, y: 22)
                    context.draw(resolved, at: center)
                    barLabelMaxX = center.x + resolved.measure(in: size).width / 2
                }

                if projectState.showsBeats {
                    beat = map.beat(after: beat)
                    time = map.seconds(atTick: beat.tick)
                } else {
                    time += interval
                }
            }
            }
    }
}

// MARK: - Timeline Ruler View
struct TimelineRulerView: View {
    /// Zoom and track height: observed so this view follows them (see
    /// `ProjectState.timelineGeometry`).
    @EnvironmentObject var timelineGeometry: TimelineGeometry
    @ObservedObject var audioEngine: AudioEngineManager
    @ObservedObject var projectState: ProjectState
    let width: CGFloat
    @StateObject private var optionKey = OptionKeyMonitor()
    /// Position of the last seek in the current ruler drag.
    @State private var seekTarget: Double?

    var body: some View {
        ZStack(alignment: .topLeading) {
            RulerTicks(audioEngine: audioEngine, projectState: projectState)

            // Under the punch handles, which win where the two overlap
            // (⌥ lets the drag through to a flag).
            SongRangeOverlay(
                audioEngine: audioEngine,
                projectState: projectState,
                width: width
            )

            PunchRangeOverlay(
                audioEngine: audioEngine,
                projectState: projectState,
                width: width
            )
            .allowsHitTesting(!optionKey.isDown)

            PlayheadBall(
                audioEngine: audioEngine,
                clock: audioEngine.transportClock,
                pixelsPerSecond: projectState.pixelsPerSecond
            )
                .allowsHitTesting(false)
        }
        .frame(width: width, height: 32)
        .contentShape(Rectangle())
        // The menu is built at each right-click from that click's x. (A
        // SwiftUI context menu read a hover position that could be stale, so
        // repeated right-clicks placed the flag at the first click.)
        .background(LaneMenuMonitor(menu: { x in flagMenu(atX: x) }))
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let clickX = max(0, value.location.x)
                    let targetTime = projectState.snappedTimelineTime(Double(clickX / projectState.pixelsPerSecond))
                    // Within one drag, seek (and so restart playback) only
                    // when the snapped position changes.
                    guard targetTime != seekTarget else { return }
                    seekTarget = targetTime
                    audioEngine.seek(
                        to: targetTime,
                        tracks: projectState.tracks,
                        fxChannels: projectState.fxChannels
                    )
                }
                .onEnded { _ in
                    seekTarget = nil
                }
        )
    }
    /// Song start / end menu for a right-click at `x` in the ruler.
    private func flagMenu(atX x: CGFloat) -> NSMenu {
        let time = projectState.snappedTimelineTime(Double(max(0, x) / max(0.001, projectState.pixelsPerSecond)))
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(ClosureMenuItem(
            String(localized: "Set Song Start Here"), symbol: nil,
            enabled: projectState.canPlaceSongStart(at: time)
        ) { [projectState] in projectState.setSongStart(time: time) })
        menu.addItem(ClosureMenuItem(
            String(localized: "Set Song End Here"), symbol: nil,
            enabled: projectState.canPlaceSongEnd(at: time)
        ) { [projectState] in projectState.setSongEnd(time: time) })
        let hasStart = projectState.songRange.startBeat != nil
        let hasEnd = projectState.songRange.endBeat != nil
        if hasStart || hasEnd {
            menu.addItem(.separator())
        }
        if hasStart {
            menu.addItem(ClosureMenuItem(String(localized: "Remove Song Start"), symbol: nil, enabled: true) { [projectState] in
                projectState.setSongStart(time: nil)
            })
        }
        if hasEnd {
            menu.addItem(ClosureMenuItem(String(localized: "Remove Song End"), symbol: nil, enabled: true) { [projectState] in
                projectState.setSongEnd(time: nil)
            })
        }
        return menu
    }
}

/// The range shared by the punch (red) and the repeat (green); gray with
/// both off.
private struct PunchRangeOverlay: View {
    /// Zoom and track height: observed so this view follows them (see
    /// `ProjectState.timelineGeometry`).
    @EnvironmentObject var timelineGeometry: TimelineGeometry
    @ObservedObject var audioEngine: AudioEngineManager
    @ObservedObject var projectState: ProjectState
    let width: CGFloat
    @State private var dragStartTime: Double?

    private var activeColor: Color? {
        if projectState.punchRange.enabled { return .red }
        // Recordings do not repeat: still on, but grey.
        return projectState.punchRange.repeats ? (audioEngine.isRecordPass ? .gray : .green) : nil
    }

    var body: some View {
        let startTime = audioEngine.tempoMap.seconds(atBeat: projectState.punchRange.startBeat)
        let endTime = audioEngine.tempoMap.seconds(atBeat: projectState.punchRange.endBeat)
        let pixelsPerSecond = max(0.001, projectState.pixelsPerSecond)
        let startX = CGFloat(startTime) * pixelsPerSecond
        let endX = CGFloat(endTime) * pixelsPerSecond

        ZStack(alignment: .topLeading) {
            // From the Record button until stop: blinks while standing by,
            // lit while recording inside the range.
            Blinking(isActive: projectState.punchRange.enabled && audioEngine.isRecordPass && !audioEngine.isPunchRecording) { isLit in
                Rectangle()
                    .fill(activeColor?.opacity(isLit ? 0.38 : 0.12) ?? Color.gray.opacity(0.08))
                    .frame(width: max(1.0, endX - startX), height: 10)
            }
            .offset(x: startX, y: 0)
            .allowsHitTesting(false)

            if activeColor != nil {
                Text(projectState.punchRange.enabled ? "PUNCH" : "REPEAT")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundColor(.white.opacity(0.95))
                    .fixedSize()
                    .offset(x: startX + 7, y: 1)
                    .allowsHitTesting(false)
            }

            punchHandle(
                x: startX,
                initialTime: startTime,
                pixelsPerSecond: pixelsPerSecond,
                isStartHandle: true
            )
            punchHandle(
                x: endX,
                initialTime: endTime,
                pixelsPerSecond: pixelsPerSecond,
                isStartHandle: false
            )
        }
        .frame(width: width, height: 32, alignment: .topLeading)
    }

    private func punchHandle(
        x: CGFloat,
        initialTime: Double,
        pixelsPerSecond: CGFloat,
        isStartHandle: Bool
    ) -> some View {
        Capsule()
            .fill(activeColor ?? Color.gray)
            .frame(width: 10, height: 14)
            .overlay(Circle().fill(Color.white).frame(width: 4, height: 4))
            .frame(width: 24, height: 32)
            .contentShape(Rectangle())
            .position(x: min(max(12.0, x), max(12.0, width - 12.0)), y: 6)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if dragStartTime == nil {
                            dragStartTime = initialTime
                        }
                        let rawTime = max(
                            0.0,
                            (dragStartTime ?? initialTime) + Double(value.translation.width) / Double(pixelsPerSecond)
                        )
                        let snappedBeat = projectState.tempoMap.beat(atSeconds: projectState.snappedTimelineTime(rawTime))
                        if isStartHandle {
                            projectState.setPunchStartBeat(
                                min(snappedBeat, projectState.punchRange.endBeat - 1.0)
                            )
                        } else {
                            projectState.setPunchEndBeat(
                                max(snappedBeat, projectState.punchRange.startBeat + 1.0)
                            )
                        }
                    }
                    .onEnded { _ in
                        dragStartTime = nil
                    }
            )
    }
}

/// Song start / end flags on the ruler. Dragging moves a flag with the grid
/// snap and shows its position in the ruler's current units.
private struct SongRangeOverlay: View {
    /// Zoom and track height: observed so this view follows them (see
    /// `ProjectState.timelineGeometry`).
    @EnvironmentObject var timelineGeometry: TimelineGeometry
    @ObservedObject var audioEngine: AudioEngineManager
    @ObservedObject var projectState: ProjectState
    let width: CGFloat
    @State private var dragStartTime: Double?
    @State private var draggedFlag: Flag?

    enum Flag {
        case start, end

        // Both flags share one colour; the pennant's direction tells them apart.
        var color: Color { Color(red: 0.35, green: 0.65, blue: 1.00) }
    }

    var body: some View {
        let pixelsPerSecond = max(0.001, projectState.pixelsPerSecond)
        ZStack(alignment: .topLeading) {
            if let start = projectState.songStartTime {
                flag(.start, time: start, pixelsPerSecond: pixelsPerSecond)
            }
            if let end = projectState.songEndTime {
                flag(.end, time: end, pixelsPerSecond: pixelsPerSecond)
            }
        }
        .frame(width: width, height: 32, alignment: .topLeading)
    }

    private func flag(_ flag: Flag, time: Double, pixelsPerSecond: CGFloat) -> some View {
        let x = CGFloat(time) * pixelsPerSecond
        return ZStack(alignment: .topLeading) {
            FlagShape(pointsRight: flag == .start)
                .fill(flag.color)
                .frame(width: 22, height: 32)
                .allowsHitTesting(false)
            if draggedFlag == flag {
                Text(positionText(time))
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.black.opacity(0.85))
                    .cornerRadius(3)
                    .fixedSize()
                    // Beside the pole, on the pennant's side.
                    .frame(width: 160, alignment: flag == .start ? .leading : .trailing)
                    .offset(x: flag == .start ? 14 : 8 - 160, y: 15)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: 22, height: 32, alignment: .topLeading)
        // Only the pennant grabs the flag; the pole and the rest of the
        // ruler move the playhead.
        .contentShape(PennantHitShape(pointsRight: flag == .start))
        .offset(x: x - 11, y: 0)
        .help(flag == .start ? "Song start" : "Song end")
        // High priority, so grabbing a flag never also moves the playhead
        // through the ruler's own drag.
        .highPriorityGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if dragStartTime == nil {
                        dragStartTime = time
                        // Shows the position tooltip from the moment of the press.
                        draggedFlag = flag
                    }
                    // A press alone leaves the flag where it is, even off the grid.
                    guard value.translation.width != 0 else { return }
                    let rawTime = (dragStartTime ?? time) + Double(value.translation.width / pixelsPerSecond)
                    let snapped = projectState.snappedTimelineTime(rawTime)
                    switch flag {
                    case .start: projectState.setSongStart(time: snapped)
                    case .end: projectState.setSongEnd(time: snapped)
                    }
                }
                .onEnded { _ in
                    dragStartTime = nil
                    draggedFlag = nil
                }
        )
    }

    /// Bar:beat:tick (480 per beat) in beat mode, h:m:s.ms in time mode.
    private func positionText(_ time: Double) -> String {
        if projectState.showsBeats {
            let map = audioEngine.tempoMap
            let tick = map.tick(atSeconds: max(0.0, time))
            let position = map.position(ofTick: tick)
            let ticksPerBeat = map.meter(atTick: tick).ticksPerBeat
            return String(format: "%03d:%02d:%03d", position.bar + 1, position.beat + 1, position.tick * 480 / ticksPerBeat)
        }
        let totalMilliseconds = Int((max(0.0, time) * 1000.0).rounded())
        let seconds = totalMilliseconds / 1000
        return String(
            format: "%02d:%02d:%02d.%03d",
            seconds / 3600, (seconds / 60) % 60, seconds % 60, totalMilliseconds % 1000
        )
    }
}

/// The playhead's head: a ball resting on the playhead line at the bottom of
/// the ruler. While the transport runs it bounces once per beat, touching
/// down on each beat; stopped, it rests wherever the playhead is.
/// The playhead line over the tracks, observing only the playhead.
struct PlayheadLine: View {
    @ObservedObject var clock: TransportClock
    let color: Color
    let pixelsPerSecond: CGFloat
    let height: CGFloat

    var body: some View {
        Rectangle()
            .fill(color)
            .frame(width: 2, height: height)
            .offset(x: CGFloat(clock.time) * pixelsPerSecond - 1)
            .allowsHitTesting(false)
    }
}

struct PlayheadBall: View {
    @ObservedObject var audioEngine: AudioEngineManager
    @ObservedObject var clock: TransportClock
    let pixelsPerSecond: CGFloat

    private static let diameter: CGFloat = 12
    private static let bounceHeight: CGFloat = 16

    /// Green while playing, red while actually recording (not while waiting
    /// for a punch-in), orange when stopped. Shared with the playhead line.
    static func color(for engine: AudioEngineManager) -> Color {
        if engine.isRecording { return .red }
        if engine.isPlaying { return .green }
        return .orange
    }

    var body: some View {
        let x = CGFloat(clock.time) * pixelsPerSecond
        let lift: CGFloat
        if audioEngine.isPlaying || audioEngine.isRecording {
            let map = audioEngine.tempoMap
            let ticks = map.ticks(atSeconds: max(0.0, clock.time))
            let bar = map.bar(atTick: Int(saturating: ticks))
            let phase = ((ticks - Double(bar.startTick)) / Double(bar.meter.ticksPerBeat)).truncatingRemainder(dividingBy: 1.0)
            lift = Self.bounceHeight * CGFloat(sin(Double.pi * phase))
        } else {
            lift = 0
        }
        return Circle()
            .fill(Self.color(for: audioEngine))
            .frame(width: Self.diameter, height: Self.diameter)
            .position(x: x, y: 32 - Self.diameter / 2 - lift)
    }
}

/// A pole down the middle of the ruler with a pennant at the top, pointing
/// into the song (right for the start flag, left for the end flag).
private struct FlagShape: Shape {
    let pointsRight: Bool

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let poleX = rect.midX
        path.addRect(CGRect(x: poleX - 0.75, y: rect.minY, width: 1.5, height: rect.height))
        let tip = pointsRight ? poleX + 10 : poleX - 10
        path.move(to: CGPoint(x: poleX, y: rect.minY + 1))
        path.addLine(to: CGPoint(x: tip, y: rect.minY + 6))
        path.addLine(to: CGPoint(x: poleX, y: rect.minY + 11))
        path.closeSubpath()
        return path
    }
}

/// The pennant of a `FlagShape` (with a little slack), where a flag can be grabbed.
private struct PennantHitShape: Shape {
    let pointsRight: Bool

    func path(in rect: CGRect) -> Path {
        let width: CGFloat = 13
        let x = pointsRight ? rect.midX - 2 : rect.midX + 2 - width
        return Path(CGRect(x: x, y: rect.minY, width: width, height: 13))
    }
}

/// Publishes whether ⌥ is held, so the ruler can let a drag through the
/// punch handles to a song flag beneath them.
private final class OptionKeyMonitor: ObservableObject {
    @Published private(set) var isDown = false
    private var monitor: Any?

    init() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let isDown = event.modifierFlags.contains(.option)
            if self?.isDown != isDown {
                self?.isDown = isDown
            }
            return event
        }
    }

    deinit {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }
}

/// Horizontal slider that only moves when its knob is dragged; clicks on the
/// track do nothing, so a click near the mixer border cannot jump the view.
/// Shifts the ruler by the scroll position, observing only that.
/// The master's [A] line, under the tracks. It stays in view however far
/// they are scrolled, and is there only while [A] is on. The triangle folds
/// it down to a track's smallest height (remembered by the app, not the
/// project).
private struct MasterAutomationLane: View {
    static let expandedHeight: CGFloat = 84
    static let collapsedHeight: CGFloat = TrackHeaderView.minimumRowHeight

    let automation: MasterVolumeAutomation
    let projectState: ProjectState
    let clock: TransportClock
    let playheadColor: Color
    let timelineWidth: CGFloat
    let laneWidth: CGFloat
    @Binding var isCollapsed: Bool

    private var height: CGFloat { isCollapsed ? Self.collapsedHeight : Self.expandedHeight }

    private var foldButton: some View {
        Button {
            isCollapsed.toggle()
        } label: {
            Image(systemName: isCollapsed ? "arrowtriangle.up.fill" : "arrowtriangle.down.fill")
                .font(.system(size: 9))
                .foregroundColor(.white.opacity(0.75))
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .help(isCollapsed ? "Expand Master Automation" : "Collapse Master Automation")
    }

    private var title: some View {
        MasterAutomationTitle(selection: projectState.automationSelection)
    }

    private var controls: some View {
        HStack(spacing: 4) {
            MasterAutomationToggle(automation: automation, projectState: projectState)
            VolumeAutomationReadout(clock: clock, owner: automation)
                .help("Automation gain at the playhead")
        }
    }

    var body: some View {
        let height = self.height
        HStack(spacing: 0) {
            Group {
                if isCollapsed {
                    // One row: the triangle, the name, A and the readout.
                    HStack(spacing: 4) {
                        foldButton
                        title
                        controls.padding(.leading, 6)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 4) {
                            foldButton
                            title
                        }
                        controls
                    }
                }
            }
            .padding(.horizontal, 10)
            .frame(width: ArrangerLayout.headerColumnWidth, height: height, alignment: .leading)
            .background(Color(red: 0.15, green: 0.16, blue: 0.18))
            // Makes the master the place dots are pasted.
            .contentShape(Rectangle())
            .onTapGesture { projectState.automationSelection.setMasterTarget(true) }
            .zIndex(1)

            ZStack(alignment: .topLeading) {
                MasterAutomationMarqueeArea(projectState: projectState, rowHeight: height)
                VolumeAutomationOverlay(
                    owner: automation,
                    selection: projectState.automationSelection,
                    projectState: projectState,
                    timelineWidth: timelineWidth,
                    rowHeight: height
                )
                PlayheadLine(
                    clock: clock,
                    color: playheadColor,
                    pixelsPerSecond: projectState.pixelsPerSecond,
                    height: height
                )
            }
            .frame(width: timelineWidth, height: height, alignment: .topLeading)
            .modifier(TimelineScrollOffset(
                scroll: projectState.timelineScroll,
                pixelsPerSecond: projectState.pixelsPerSecond
            ))
            .frame(width: laneWidth, height: height, alignment: .leading)
            .clipped()
            .background(Color(red: 0.08, green: 0.09, blue: 0.11))
            // On the part in view, unscrolled, so the click's x is turned
            // into the lane's here.
            .background(LaneMenuMonitor(
                menu: { _ in nil },
                pointMenu: { location in
                    let scroll = projectState.timelineScroll
                    let offset = scroll.trackOffset ?? CGFloat(scroll.time) * projectState.pixelsPerSecond
                    return VolumeAutomationMenu.menu(
                        at: CGPoint(x: location.x + offset, y: location.y),
                        owner: automation,
                        projectState: projectState,
                        rowHeight: height
                    )
                }
            ))
        }
        .frame(height: height)
        .overlay(alignment: .top) {
            Rectangle().fill(Color.white.opacity(0.25)).frame(height: 1).allowsHitTesting(false)
        }
    }
}

private struct TimelineScrollOffset: ViewModifier {
    @ObservedObject var scroll: TimelineScrollPosition
    let pixelsPerSecond: CGFloat

    func body(content: Content) -> some View {
        // The tracks' real offset, so the ball and the playhead line agree
        // even mid-zoom (see `TimelineScrollPosition.trackOffset`).
        content.offset(x: -(scroll.trackOffset ?? CGFloat(scroll.time) * pixelsPerSecond))
    }
}

/// The tracks' horizontal scroll bar, observing only the scroll position.
private struct TimelineScrollBar: View {
    @ObservedObject var scroll: TimelineScrollPosition
    let projectState: ProjectState
    let duration: Double
    let visibleDuration: Double

    var body: some View {
        ScrollThumbBar(offset: scroll.time, maximum: max(0, duration - visibleDuration), page: visibleDuration) {
            projectState.timelineScrollTime = $0
        }
    }
}

/// Scroll, in one direction, of a view that scrolls itself (the mixer's
/// strips, the piano roll), for a `PanelScrollBar`: offset 0...maximum in the view's own
/// units, how much of it shows (`page`), and how to scroll it.
final class PanelScrollPosition: ObservableObject {
    @Published private(set) var offset: Double = 0
    @Published private(set) var maximum: Double = 0
    @Published private(set) var page: Double = 1
    var scroll: (Double) -> Void = { _ in }

    /// Published on the next turn of the main queue: the views report from
    /// inside layout and drawing, where SwiftUI must not be changed.
    func report(offset: Double, maximum: Double, page: Double) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let maximum = max(0, maximum)
            let offset = min(max(0, offset), maximum)
            if abs(self.maximum - maximum) >= 0.5 { self.maximum = maximum }
            if abs(self.offset - offset) >= 0.5 { self.offset = offset }
            if abs(self.page - page) >= 0.5 { self.page = page }
        }
    }
}

/// The horizontal scroll bar of the mixer and the piano roll, the same as
/// the arranger's.
struct PanelScrollBar: View {
    static let height: CGFloat = 16
    @ObservedObject var position: PanelScrollPosition
    var leading: CGFloat = 0

    var body: some View {
        ScrollThumbBar(offset: position.offset, maximum: position.maximum, page: position.page) {
            position.scroll($0)
        }
        .padding(.leading, leading)
        .frame(height: Self.height)
        .background(Color(red: 0.12, green: 0.13, blue: 0.15))
    }
}

/// The same bar standing up, at the right edge of the tracks and the piano roll. `top` and
/// `bottom` leave out what does not scroll with it.
struct PanelVerticalScrollBar: View {
    @ObservedObject var position: PanelScrollPosition
    var top: CGFloat = 0
    var bottom: CGFloat = 0

    var body: some View {
        ScrollThumbBar(axis: .vertical, offset: position.offset, maximum: position.maximum, page: position.page) {
            position.scroll($0)
        }
        .padding(.top, top)
        .padding(.bottom, bottom)
        .frame(width: PanelScrollBar.height)
        .background(Color(red: 0.12, green: 0.13, blue: 0.15))
    }
}

/// A scroll bar as macOS draws them: the thumb's place and length show the
/// visible part of the whole. Drag the thumb; a click beside it moves one
/// view, or to that spot if System Settings says so.
///
/// Not an `NSScroller`: that one tracks the mouse in a run loop mode of its
/// own, in which the playhead and the meters stand still.
private struct ScrollThumbBar: View {
    var axis: Axis = .horizontal
    let offset: Double
    let maximum: Double
    /// How much shows, in the units of `offset`.
    let page: Double
    let onScroll: (Double) -> Void
    /// The offset at the start of a drag of the thumb.
    @State private var dragStart: Double?
    @State private var isPressed = false
    @State private var isHovered = false

    private static let shortestThumb: CGFloat = 30
    private static let margin: CGFloat = 3

    var body: some View {
        GeometryReader { geometry in
            let isVertical = axis == .vertical
            let length = max(1, (isVertical ? geometry.size.height : geometry.size.width) - Self.margin * 2)
            let thumb = min(length, max(Self.shortestThumb, length * CGFloat(page / max(1e-9, page + maximum))))
            let travel = length - thumb
            let thumbStart = Self.margin + (maximum > 0 ? travel * CGFloat(min(1, max(0, offset / maximum))) : 0)
            ZStack(alignment: isVertical ? .top : .leading) {
                Color.white.opacity(0.05)
                // Nothing to scroll: only the empty track, as in macOS.
                if maximum > 0 {
                    Capsule()
                        .fill(Color.white.opacity(dragStart != nil ? 0.62 : (isHovered ? 0.5 : 0.36)))
                        .frame(width: isVertical ? 9 : thumb, height: isVertical ? thumb : 9)
                        .offset(x: isVertical ? 0 : thumbStart, y: isVertical ? thumbStart : 0)
                }
            }
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        guard maximum > 0 else { return }
                        if !isPressed {
                            isPressed = true
                            press(at: isVertical ? drag.startLocation.y : drag.startLocation.x,
                                  thumbStart: thumbStart, thumb: thumb, travel: travel)
                        }
                        guard let dragStart, travel > 0 else { return }
                        let moved = isVertical ? drag.translation.height : drag.translation.width
                        scroll(to: dragStart + Double(moved / travel) * maximum)
                    }
                    .onEnded { _ in
                        isPressed = false
                        dragStart = nil
                    }
            )
        }
    }

    private func press(at spotOnBar: CGFloat, thumbStart: CGFloat, thumb: CGFloat, travel: CGFloat) {
        if spotOnBar >= thumbStart, spotOnBar <= thumbStart + thumb {
            dragStart = min(maximum, max(0, offset))
        } else if UserDefaults.standard.bool(forKey: "AppleScrollerPagingBehavior"), travel > 0 {
            let spot = min(maximum, max(0, Double((spotOnBar - Self.margin - thumb / 2) / travel) * maximum))
            dragStart = spot
            onScroll(spot)
        } else {
            scroll(to: offset + (spotOnBar < thumbStart ? -page : page) * 0.9)
        }
    }

    private func scroll(to target: Double) {
        onScroll(min(maximum, max(0, target)))
    }
}

/// Watches scroll-wheel and trackpad pinch events that land inside the
/// arranger and hands them to `onWheel` / `onMagnify`; events they consume do
/// not reach the scroll views.
private final class WeakScrollView {
    weak var scrollView: NSScrollView?
}

/// Whether the pointer is over the visible track rows. SwiftUI shows a
/// `.help` tooltip of a header scrolled out under the mixer when the pointer
/// is over the mixer, so the headers' tooltips are given only while the
/// pointer is inside the rows. An object, so that entering and leaving
/// updates just the tooltips, not the whole arranger.
final class TrackRowsPointer: ObservableObject {
    @Published var isInside = false
}

private struct TrackRowsPointerKey: EnvironmentKey {
    static let defaultValue: TrackRowsPointer? = nil
}

extension EnvironmentValues {
    var trackRowsPointer: TrackRowsPointer? {
        get { self[TrackRowsPointerKey.self] }
        set { self[TrackRowsPointerKey.self] = newValue }
    }
}

extension View {
    /// `.help` for a view inside the track rows (see `TrackRowsPointer`).
    func trackRowHelp(_ key: LocalizedStringKey) -> some View {
        modifier(TrackRowHelp(key: key))
    }
}

private struct TrackRowHelp: ViewModifier {
    @Environment(\.trackRowsPointer) private var pointer
    let key: LocalizedStringKey

    func body(content: Content) -> some View {
        if let pointer {
            PointerGatedHelp(content: content, key: key, pointer: pointer)
        } else {
            content.help(key)
        }
    }
}

private struct PointerGatedHelp<Content: View>: View {
    let content: Content
    let key: LocalizedStringKey
    @ObservedObject var pointer: TrackRowsPointer

    var body: some View {
        content.help(pointer.isInside ? Text(key) : Text(verbatim: ""))
    }
}

/// What the arranger keeps while following `timelineScrollTime`. A plain
/// object, not `@State` values: these are written on every zoom step and
/// every scroll, and as state each write rebuilt the whole arranger once more
/// on top of the update the zoom itself needs.
private final class ScrollFollow {
    /// Scroll time last read from the track scroll view, so that a change
    /// coming from the user's own scrolling is not sent back to it.
    var scrolledTime: Double?
    /// Offset a scroll is heading for; offsets reported before it lands are
    /// stale.
    var requestedOffset: CGFloat?
    /// Vertical offset a track height change is heading for (see
    /// `zoomTrackHeight`).
    var requestedVerticalOffset: CGFloat?
}

/// Finds the scroll view it sits in, and calls `onContentResize` when that
/// scroll view's content changes size, and `onChange` when it scrolls or it
/// or its content changes size.
private struct VerticalScrollObserver: NSViewRepresentable {
    let scrollView: WeakScrollView
    let onContentResize: () -> Void
    let onChange: () -> Void

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.scrollViewBox = scrollView
        view.onContentResize = onContentResize
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: ObserverView, context: Context) {
        nsView.onContentResize = onContentResize
        nsView.onChange = onChange
    }

    final class ObserverView: NSView {
        var onContentResize: (() -> Void)?
        var onChange: (() -> Void)?
        var scrollViewBox: WeakScrollView?
        private weak var documentView: NSView?
        private weak var clipView: NSClipView?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let documentView {
                NotificationCenter.default.removeObserver(
                    self, name: NSView.frameDidChangeNotification, object: documentView
                )
                self.documentView = nil
            }
            if let clipView {
                for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
                    NotificationCenter.default.removeObserver(self, name: name, object: clipView)
                }
                self.clipView = nil
            }
            guard window != nil, let scrollView = enclosingScrollView else { return }
            scrollViewBox?.scrollView = scrollView
            let clip = scrollView.contentView
            clipView = clip
            clip.postsBoundsChangedNotifications = true
            clip.postsFrameChangedNotifications = true
            // The bounds for a scroll, the frame for a resize of the panel.
            for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(visiblePartDidChange), name: name, object: clip
                )
            }
            defer { onChange?() }
            if let document = scrollView.documentView {
                documentView = document
                document.postsFrameChangedNotifications = true
                NotificationCenter.default.addObserver(
                    self,
                    selector: #selector(documentFrameDidChange),
                    name: NSView.frameDidChangeNotification,
                    object: document
                )
            }
        }

        @objc private func documentFrameDidChange() {
            onContentResize?()
            onChange?()
        }

        @objc private func visiblePartDidChange() {
            onChange?()
        }
    }
}

/// Reports the horizontal offset of the scroll view it sits in whenever that
/// scroll view scrolls, however the scroll was made.
private struct ScrollOffsetObserver: NSViewRepresentable {
    let scrollView: WeakScrollView
    /// Called when the scrolled content changes size.
    var onContentResize: () -> Void = {}
    let onScroll: (CGFloat) -> Void

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.scrollViewBox = scrollView
        view.onScroll = onScroll
        view.onContentResize = onContentResize
        return view
    }

    func updateNSView(_ nsView: ObserverView, context: Context) {
        nsView.onScroll = onScroll
        nsView.onContentResize = onContentResize
    }

    final class ObserverView: NSView {
        var onScroll: ((CGFloat) -> Void)?
        var onContentResize: (() -> Void)?
        var scrollViewBox: WeakScrollView?
        private weak var clipView: NSClipView?
        private weak var documentView: NSView?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let clipView {
                NotificationCenter.default.removeObserver(
                    self, name: NSView.boundsDidChangeNotification, object: clipView
                )
                self.clipView = nil
            }
            if let documentView {
                NotificationCenter.default.removeObserver(
                    self, name: NSView.frameDidChangeNotification, object: documentView
                )
                self.documentView = nil
            }
            guard window != nil, let scrollView = enclosingScrollView else { return }
            let clip = scrollView.contentView
            scrollViewBox?.scrollView = scrollView
            clipView = clip
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(boundsDidChange),
                name: NSView.boundsDidChangeNotification,
                object: clip
            )
            if let document = scrollView.documentView {
                documentView = document
                document.postsFrameChangedNotifications = true
                NotificationCenter.default.addObserver(
                    self,
                    selector: #selector(documentFrameDidChange),
                    name: NSView.frameDidChangeNotification,
                    object: document
                )
            }
        }

        @objc private func documentFrameDidChange() {
            onContentResize?()
        }

        @objc private func boundsDidChange() {
            guard let clipView else { return }
            onScroll?(clipView.bounds.origin.x)
        }
    }
}

private struct ArrangerWheelMonitor: NSViewRepresentable {
    let onWheel: (NSEvent, CGPoint) -> Bool
    let onMagnify: (NSEvent, CGPoint) -> Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(onWheel: onWheel, onMagnify: onMagnify)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.view = view
        context.coordinator.startMonitoring()
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onWheel = onWheel
        context.coordinator.onMagnify = onMagnify
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stopMonitoring()
    }

    final class Coordinator {
        var onWheel: (NSEvent, CGPoint) -> Bool
        var onMagnify: (NSEvent, CGPoint) -> Bool
        weak var view: NSView?
        private var monitor: Any?

        init(onWheel: @escaping (NSEvent, CGPoint) -> Bool, onMagnify: @escaping (NSEvent, CGPoint) -> Bool) {
            self.onWheel = onWheel
            self.onMagnify = onMagnify
        }

        func startMonitoring() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { [weak self] event in
                guard let self,
                      let view = self.view,
                      let window = view.window,
                      event.window === window else {
                    return event
                }
                let point = view.convert(event.locationInWindow, from: nil)
                guard view.bounds.contains(point) else { return event }
                // Hand the handlers a top-left origin, matching SwiftUI.
                let topLeftPoint = CGPoint(
                    x: point.x,
                    y: view.isFlipped ? point.y : view.bounds.height - point.y
                )
                let consumed = event.type == .magnify
                    ? self.onMagnify(event, topLeftPoint)
                    : self.onWheel(event, topLeftPoint)
                return consumed ? nil : event
            }
        }

        func stopMonitoring() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }
}

/// Shaded band over each track in the time selection; a take's range is
/// shown inverted.
private struct TimeSelectionHighlight: View {
    let selection: TimeSelection
    @ObservedObject var projectState: ProjectState
    @EnvironmentObject var timelineGeometry: TimelineGeometry
    /// Counts height changes of single tracks: the project does not publish
    /// them, and a track's place depends on those above it, too.
    @State private var heightChanges = 0

    var body: some View {
        let _ = heightChanges
        let x = CGFloat(selection.start) * projectState.pixelsPerSecond
        let width = max(1.0, CGFloat(selection.end - selection.start) * projectState.pixelsPerSecond)
        let tracks = projectState.visibleTracks
        ZStack(alignment: .topLeading) {
            ForEach(tracks.filter { selection.trackIDs.contains($0.id) }) { track in
                let isTake = track.kind == .take
                Rectangle()
                    .fill(isTake ? Color(white: 0.9) : Color.white.opacity(0.14))
                    .overlay(
                        Rectangle()
                            .stroke(Color.white.opacity(isTake ? 0 : 0.6), lineWidth: 1)
                    )
                    .blendMode(isTake ? .difference : .normal)
                    .frame(
                        width: width,
                        height: TrackHeaderView.rowHeight(for: track, scale: projectState.trackHeightScale)
                    )
                    .offset(x: x, y: projectState.trackTopY(for: track.id))
            }
        }
        .allowsHitTesting(false)
        .onReceive(Publishers.MergeMany(tracks.map { $0.$trackHeight.dropFirst() })) { _ in
            heightChanges += 1
        }
    }
}
