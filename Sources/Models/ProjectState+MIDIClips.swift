import AppKit

/// A MIDI clip on the clipboard, with its place relative to the copied
/// block's first clip and top track.
public struct MIDIClipboardClip {
    let lengthTicks: Int
    let contentOffsetTicks: Int
    let isMuted: Bool
    let notes: [MIDINote]
    let events: [MIDIChannelEvent]
    var tickOffset: Int
    var trackOffset: Int
}

// MARK: - A time range on MIDI clips

extension MIDIClip {
    /// A range edge this close to an end of the clip counts as that end, so
    /// a drag that just misses it leaves no sliver.
    private static let shortestPieceTicks = 10

    /// The part of the clip inside `range`; nil when it is outside.
    func part(in range: Range<Int>) -> Range<Int>? {
        guard range.lowerBound < endTick, range.upperBound > startTick else { return nil }
        let shortest = Self.shortestPieceTicks
        var start = max(range.lowerBound, startTick)
        var end = min(range.upperBound, endTick)
        if start - startTick < shortest { start = startTick }
        if endTick - end < shortest { end = endTick }
        guard end - start >= shortest || (start == startTick && end == endTick) else { return nil }
        return start..<end
    }

    /// Cuts the clip down to `range` of it, its notes staying in place.
    func keep(_ range: Range<Int>) {
        contentOffsetTicks += range.lowerBound - startTick
        startTick = range.lowerBound
        lengthTicks = range.count
    }

    /// A new clip holding `range` of this one.
    func piece(_ range: Range<Int>) -> MIDIClip {
        let piece = duplicate(at: startTick)
        piece.keep(range)
        return piece
    }
}

extension AudioTrack {
    /// The MIDI inside `range`, as new clips.
    func midiPieces(in range: Range<Int>) -> [MIDIClip] {
        midiClips.compactMap { clip in clip.part(in: range).map(clip.piece) }
    }

    /// Splits the MIDI clips at both edges of `range` and puts the pieces cut
    /// out on top, as `splitAtTimeSelection` does with audio.
    func splitMIDI(atEdgesOf range: Range<Int>) {
        var cut: Set<UUID> = []
        for clip in midiClips {
            guard let part = clip.part(in: range), part.count < clip.lengthTicks else { continue }
            if part.upperBound < clip.endTick {
                insertMIDIClip(clip.piece(part.upperBound..<clip.endTick), above: clip.id)
            }
            if part.lowerBound > clip.startTick {
                let inside = clip.piece(part)
                insertMIDIClip(inside, above: clip.id)
                cut.insert(inside.id)
                clip.keep(clip.startTick..<part.lowerBound)
            } else {
                clip.keep(part)
                cut.insert(clip.id)
            }
        }
        guard !cut.isEmpty else { return }
        reorderMIDIClips(ClipLayering.raising(cut, primary: nil, in: midiClips.map(\.id)))
    }

    /// Removes the MIDI inside `range`.
    func removeMIDI(in range: Range<Int>) {
        for clip in midiClips {
            guard let part = clip.part(in: range) else { continue }
            if part.lowerBound > clip.startTick {
                if part.upperBound < clip.endTick {
                    insertMIDIClip(clip.piece(part.upperBound..<clip.endTick), above: clip.id)
                }
                clip.keep(clip.startTick..<part.lowerBound)
            } else if part.upperBound < clip.endTick {
                clip.keep(part.upperBound..<clip.endTick)
            } else {
                removeMIDIClip(id: clip.id)
            }
        }
    }

    /// Keeps only the MIDI inside `range`.
    func cropMIDI(to range: Range<Int>) {
        for clip in midiClips {
            if let part = clip.part(in: range) {
                clip.keep(part)
            } else {
                removeMIDIClip(id: clip.id)
            }
        }
    }
}

// MARK: - MIDI clips in the arranger

extension ProjectState {
    /// Shortest MIDI clip a trim leaves: a sixteenth note.
    static let minimumMIDIClipTicks = MIDITiming.ticksPerBeat / 4

    var hasMIDISelection: Bool {
        tracks.contains { !$0.selectedMIDIClipIDs.isEmpty }
    }

    /// Timeline ticks of a time in seconds, on the beat grid while snapping.
    func snappedTick(seconds: Double) -> Int {
        tempoMap.tick(atSeconds: snappedTimelineTime(seconds))
    }

    /// The time range in ticks.
    func ticks(of selection: TimeSelection) -> Range<Int> {
        let map = tempoMap
        let start = map.tick(atSeconds: selection.start)
        return start..<max(start, map.tick(atSeconds: selection.end))
    }

    // MARK: Selection

    /// Selects the clip alone (or adds it to / removes it from the
    /// selection with `toggle`), and makes its track current.
    public func selectMIDIClip(trackId: UUID, clipId: UUID, toggle: Bool = false) {
        timeSelection = nil
        clearAutomationSelection()
        for track in tracks {
            if toggle {
                if track.id == trackId {
                    if track.selectedMIDIClipIDs.contains(clipId) {
                        track.selectedMIDIClipIDs.remove(clipId)
                    } else {
                        track.selectedMIDIClipIDs.insert(clipId)
                    }
                }
            } else {
                track.selectedClipIDs = []
                track.selectedMIDIClipIDs = track.id == trackId ? [clipId] : []
            }
        }
        selectedTrackId = trackId
    }

    var selectedMIDIClips: [(track: AudioTrack, clip: MIDIClip)] {
        tracks.flatMap { track in
            track.midiClips.filter { track.selectedMIDIClipIDs.contains($0.id) }.map { (track, $0) }
        }
    }

    // MARK: Creating

    /// Double-click on an empty part of an instrument lane: a new empty clip,
    /// one bar long, from the start of the bar clicked (as a MIDI recording
    /// starts one), selected and opened in the piano roll. One undo step.
    public func createMIDIClip(trackId: UUID, atTime time: Double) {
        createMIDIClip(trackId: trackId, atTick: tempoMap.tick(atSeconds: max(0.0, time)))
    }

    /// Double-click outside the open clip in the piano roll: the track's
    /// clip at `tick` (timeline ticks) opens there; with none, a new one as
    /// `createMIDIClip` makes.
    public func openOrCreateMIDIClip(trackId: UUID, atTick tick: Int) {
        guard !audioEngine.isRecording,
              let track = tracks.first(where: { $0.id == trackId }) else { return }
        // The topmost clip there (later clips lie on top).
        if let clip = track.midiClips.last(where: { tick >= $0.startTick && tick < $0.endTick }) {
            selectMIDIClip(trackId: track.id, clipId: clip.id)
            openPianoRoll(trackId: track.id, clipId: clip.id)
            return
        }
        createMIDIClip(trackId: trackId, atTick: tick)
    }

    func createMIDIClip(trackId: UUID, atTick tick: Int) {
        guard !audioEngine.isRecording,
              let track = tracks.first(where: { $0.id == trackId }),
              track.kind == .instrument else { return }
        let bar = tempoMap.bar(atTick: tick)
        let clip = MIDIClip(startTick: bar.startTick, lengthTicks: bar.meter.ticksPerBar)
        beginClipEdit()
        track.restoreMIDIClip(clip)
        endClipEdit()
        audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
        selectMIDIClip(trackId: track.id, clipId: clip.id)
        openPianoRoll(trackId: track.id, clipId: clip.id)
    }

    // MARK: Dragging

    /// Starts moving the selected MIDI clips; with `copy` (Option-drag)
    /// copies stay where the clips were.
    public func beginMIDIClipDrag(copy: Bool) {
        beginClipEdit()
        midiDragStarts = Dictionary(selectedMIDIClips.map { ($0.clip.id, $0.clip.startTick) }, uniquingKeysWith: { first, _ in first })
        dragCopyIDs = []
        guard copy else { return }
        for (track, clip) in selectedMIDIClips {
            let duplicate = clip.duplicate(at: clip.startTick)
            dragCopyIDs.insert(duplicate.id)
            track.insertMIDIClip(duplicate, below: clip.id)
        }
    }

    /// Moves the selected clips `deltaTicks` from where the drag began; the
    /// earliest stops at the timeline's start.
    public func updateMIDIClipDrag(deltaTicks: Int) {
        let earliest = midiDragStarts.values.min() ?? 0
        let delta = max(-earliest, deltaTicks)
        for (_, clip) in selectedMIDIClips {
            if let start = midiDragStarts[clip.id] {
                clip.startTick = start + delta
            }
        }
    }

    /// Ends the drag, moving the clips `trackDelta` instrument tracks down
    /// (up when negative) when every one of them has one to land on.
    public func endMIDIClipDrag(trackDelta: Int) {
        var isMoved = selectedMIDIClips.contains { _, clip in midiDragStarts[clip.id].map { $0 != clip.startTick } ?? false }
        defer {
            // As for audio clips: no copy exactly under its original.
            if !isMoved {
                for track in tracks {
                    for clip in track.midiClips where dragCopyIDs.contains(clip.id) {
                        track.removeMIDIClip(id: clip.id)
                    }
                }
            }
            midiDragStarts = [:]
            dragCopyIDs = []
            endClipEdit()
            audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
        }
        guard trackDelta != 0 else { return }
        let lanes = visibleTracks.filter { $0.kind == .instrument }
        var moves: [(clip: MIDIClip, from: AudioTrack, to: AudioTrack)] = []
        for (track, clip) in selectedMIDIClips {
            guard let index = lanes.firstIndex(where: { $0 === track }),
                  lanes.indices.contains(index + trackDelta) else { return }
            moves.append((clip, track, lanes[index + trackDelta]))
        }
        isMoved = isMoved || !moves.isEmpty
        for move in moves {
            move.from.removeMIDIClip(id: move.clip.id)
            move.to.restoreMIDIClip(move.clip)
            move.to.selectedMIDIClipIDs.insert(move.clip.id)
        }
        if let destination = moves.first?.to {
            selectedTrackId = destination.id
        }
    }

    // MARK: Trimming

    /// Moves the clip's left edge to `tick`, keeping its notes in place.
    public func trimMIDIClipStart(_ clip: MIDIClip, to tick: Int) {
        let start = min(max(0, tick), clip.endTick - Self.minimumMIDIClipTicks)
        let delta = start - clip.startTick
        guard delta != 0 else { return }
        clip.contentOffsetTicks += delta
        clip.lengthTicks -= delta
        clip.startTick = start
    }

    /// Moves the clip's right edge to `tick`.
    public func trimMIDIClipEnd(_ clip: MIDIClip, to tick: Int) {
        clip.lengthTicks = max(Self.minimumMIDIClipTicks, tick - clip.startTick)
    }

    // MARK: Commands (right-click menu and keys)

    /// The clips a menu on `clipId` acts on: the selection when the clip is
    /// in it, else the clip alone (which is then selected).
    private func midiMenuTargets(trackId: UUID, clipId: UUID) -> [(track: AudioTrack, clip: MIDIClip)] {
        guard let track = tracks.first(where: { $0.id == trackId }) else { return [] }
        if !track.selectedMIDIClipIDs.contains(clipId) {
            selectMIDIClip(trackId: trackId, clipId: clipId)
        }
        return selectedMIDIClips
    }

    public func toggleMuteMIDIClips(trackId: UUID, clipId: UUID) {
        let targets = midiMenuTargets(trackId: trackId, clipId: clipId)
        guard !targets.isEmpty else { return }
        beginClipEdit()
        // All muted → unmute all; otherwise mute all.
        let mute = !targets.allSatisfy { $0.clip.isMuted }
        for (_, clip) in targets {
            clip.isMuted = mute
        }
        endClipEdit()
        audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
    }

    /// Copies the clips to the playhead (the block's first clip starting
    /// there, as for audio clips); the copies become the selection.
    public func duplicateMIDIClips(trackId: UUID, clipId: UUID) {
        let targets = midiMenuTargets(trackId: trackId, clipId: clipId)
        guard let blockStart = targets.map(\.clip.startTick).min() else { return }
        let offset = tempoMap.tick(atSeconds: audioEngine.currentTime) - blockStart
        beginClipEdit()
        clearSelection()
        for (track, clip) in targets {
            let copy = clip.duplicate(at: max(0, clip.startTick + offset))
            track.restoreMIDIClip(copy)
            track.selectedMIDIClipIDs.insert(copy.id)
        }
        endClipEdit()
        audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
    }

    /// Splits the clips the playhead crosses at the playhead.
    public func splitMIDIClips(trackId: UUID, clipId: UUID) {
        let targets = midiMenuTargets(trackId: trackId, clipId: clipId)
        splitMIDIClips(targets, at: tempoMap.tick(atSeconds: audioEngine.currentTime))
    }

    /// Splits the selected MIDI clips at the playhead.
    public func splitSelectedMIDIClips() {
        splitMIDIClips(selectedMIDIClips, at: tempoMap.tick(atSeconds: audioEngine.currentTime))
    }

    private func splitMIDIClips(_ targets: [(track: AudioTrack, clip: MIDIClip)], at tick: Int) {
        guard canChangeInstrument else { return }
        let splittable = targets.filter {
            tick - $0.clip.startTick >= Self.minimumMIDIClipTicks && $0.clip.endTick - tick >= Self.minimumMIDIClipTicks
        }
        guard !splittable.isEmpty else { return }
        beginClipEdit()
        for (track, clip) in splittable {
            let right = clip.duplicate(at: tick)
            right.contentOffsetTicks = clip.contentOffsetTicks + (tick - clip.startTick)
            right.lengthTicks = clip.endTick - tick
            clip.lengthTicks = tick - clip.startTick
            track.insertMIDIClip(right, above: clip.id)
            track.selectedMIDIClipIDs = [right.id]
        }
        endClipEdit()
        audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
    }

    /// True when some track has two or more MIDI clips selected.
    public var canMergeMIDIClips: Bool {
        tracks.contains { $0.selectedMIDIClipIDs.count >= 2 }
    }

    /// Joins the selected MIDI clips of each track into one clip, from the
    /// first one's start to the last one's end. It holds what the clips play:
    /// trimmed-off notes are left out, notes cut at a clip's end keep that
    /// length, and the notes of a muted clip become muted notes.
    public func mergeSelectedMIDIClips() {
        guard !audioEngine.isRecording, canMergeMIDIClips else { return }
        beginClipEdit()
        for track in tracks where track.selectedMIDIClipIDs.count >= 2 {
            let clips = track.midiClips.filter { track.selectedMIDIClipIDs.contains($0.id) }
            guard let start = clips.map(\.startTick).min(),
                  let end = clips.map(\.endTick).max() else { continue }
            var notes: [MIDINote] = []
            var events: [MIDIChannelEvent] = []
            for clip in clips {
                for note in clip.audibleNotes {
                    let on = clip.timelineTick(ofContentTick: note.startTick)
                    let off = min(clip.timelineTick(ofContentTick: note.endTick), clip.endTick)
                    var merged = note
                    merged.startTick = on - start
                    merged.lengthTicks = max(1, off - on)
                    merged.isMuted = note.isMuted || clip.isMuted
                    notes.append(merged)
                }
                let visible = clip.contentOffsetTicks..<(clip.contentOffsetTicks + clip.lengthTicks)
                // A muted clip's controller moves are not heard; they are dropped.
                for event in clip.events where !clip.isMuted && visible.contains(event.tick) {
                    var merged = event
                    merged.tick = clip.timelineTick(ofContentTick: event.tick) - start
                    events.append(merged)
                }
            }
            notes.sort { ($0.startTick, $0.pitch) < ($1.startTick, $1.pitch) }
            events.sort { $0.tick < $1.tick }
            let merged = MIDIClip(startTick: start, lengthTicks: end - start, notes: notes, events: events)
            // The merged clip takes the place of the topmost of the clips.
            if let top = clips.last {
                track.insertMIDIClip(merged, above: top.id)
            }
            for clip in clips {
                track.removeMIDIClip(id: clip.id)
            }
            track.selectedMIDIClipIDs = [merged.id]
        }
        endClipEdit()
        audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
    }

    // MARK: Sustain pedal into notes

    /// What writing the sustain pedal into the notes changes.
    struct SustainConversion {
        struct ClipChange {
            let track: AudioTrack
            let clip: MIDIClip
            let notes: [MIDINote]
            let events: [MIDIChannelEvent]
            let lengthTicks: Int
        }

        /// A press that holds notes of a clip and is not released in the clip
        /// nor within two bars after its end, in timeline ticks.
        struct LongPress {
            let trackName: String
            let startTick: Int
            let clipEndTick: Int
            /// nil: never released.
            let endTick: Int?
        }

        var changes: [ClipChange] = []
        var longPresses: [LongPress] = []
        /// Notes whose length changes, and clips that grow.
        var noteCount = 0
        var grownClipCount = 0
    }

    /// One time the pedal is down on a channel, in timeline ticks.
    private struct PedalPress {
        let channel: UInt8
        let startTick: Int
        var endTick: Int?
        /// A clip that is not converted also has the pedal down in it.
        var isHeldElsewhere: Bool
        /// The event that ends it.
        var release: (clipID: UUID, eventIndex: Int)?
    }

    /// The pedal presses `clips` play together. As in instruments that know
    /// only on and off, 64 and up is down.
    private static func pedalPresses(in clips: [MIDIClip], converting targets: Set<UUID>) -> [PedalPress] {
        var events: [(tick: Int, channel: UInt8, isDown: Bool, clipID: UUID, index: Int)] = []
        for clip in clips {
            let visible = clip.contentOffsetTicks..<(clip.contentOffsetTicks + clip.lengthTicks)
            for (index, event) in clip.events.enumerated() where event.isSustain && visible.contains(event.tick) {
                events.append((clip.timelineTick(ofContentTick: event.tick), event.channel, event.data2 >= 64, clip.id, index))
            }
        }
        let order = events.indices.sorted { (events[$0].tick, $0) < (events[$1].tick, $1) }
        var presses: [PedalPress] = []
        var open: [UInt8: PedalPress] = [:]
        for event in order.map({ events[$0] }) {
            if event.isDown {
                let isElsewhere = !targets.contains(event.clipID)
                if open[event.channel] == nil {
                    open[event.channel] = PedalPress(channel: event.channel, startTick: event.tick, isHeldElsewhere: isElsewhere)
                } else if isElsewhere {
                    open[event.channel]?.isHeldElsewhere = true
                }
            } else if var press = open.removeValue(forKey: event.channel) {
                press.endTick = event.tick
                press.release = (event.clipID, event.index)
                presses.append(press)
            }
        }
        return presses + open.values
    }

    /// Works out the notes the pedal holds in the selected MIDI clips; nil
    /// when it does nothing there. A note let go while the pedal is down lasts
    /// until the pedal comes up, or until the same key sounds again. The pedal
    /// and the keys are those of the whole track, as in playback: a press may
    /// end in the next clip.
    func sustainConversion() -> SustainConversion? {
        var result = SustainConversion()
        let map = tempoMap
        var hasPedal = false
        for track in tracks where !track.selectedMIDIClipIDs.isEmpty {
            let playing = track.midiClips.filter { !$0.isMuted }
            for clip in track.midiClips where track.selectedMIDIClipIDs.contains(clip.id) {
                // A muted clip is not heard with the others.
                let sources = clip.isMuted ? [clip] : playing
                var presses = Self.pedalPresses(in: sources, converting: track.selectedMIDIClipIDs)
                var strikes: [Int: [Int]] = [:]
                for source in sources {
                    for note in source.audibleNotes where !note.isMuted {
                        strikes[Int(note.channel) << 7 | Int(note.pitch), default: []]
                            .append(source.timelineTick(ofContentTick: note.startTick))
                    }
                }
                for key in strikes.keys { strikes[key]?.sort() }

                let twoBars = 2 * map.meter(atTick: clip.endTick).ticksPerBar
                let visible = clip.contentOffsetTicks..<(clip.contentOffsetTicks + clip.lengthTicks)
                // A press the track does not end soon after the clip: a release
                // hidden behind the clip's end (a trim or split) ends it.
                for position in presses.indices where presses[position].startTick < clip.endTick {
                    let end = presses[position].endTick
                    if let end, end - clip.endTick <= twoBars { continue }
                    let channel = presses[position].channel
                    guard let hidden = clip.events.lazy.filter({
                        $0.isSustain && $0.channel == channel && $0.data2 < 64 && $0.tick >= visible.upperBound
                    }).map(\.tick).min() else { continue }
                    let release = clip.timelineTick(ofContentTick: hidden)
                    if end == nil || release - clip.endTick <= twoBars { presses[position].endTick = release }
                }
                var ends: [Int: Int] = [:]
                var held: Set<Int> = []
                var longPresses: [Int: SustainConversion.LongPress] = [:]
                for (index, note) in clip.notes.enumerated() where visible.contains(note.startTick) {
                    let on = clip.timelineTick(ofContentTick: note.startTick)
                    // A note is heard to its clip's end at most.
                    let off = min(clip.timelineTick(ofContentTick: note.endTick), clip.endTick)
                    ends[index] = off
                    guard let position = presses.firstIndex(where: {
                        $0.channel == note.channel && $0.startTick < off && off <= $0.endTick ?? .max
                    }) else { continue }
                    let press = presses[position]
                    var end = press.endTick ?? clip.endTick
                    if let next = strikes[Int(note.channel) << 7 | Int(note.pitch)]?.first(where: { $0 > on }) {
                        end = min(end, next)
                    }
                    guard end != off else { continue }
                    ends[index] = end
                    held.insert(index)
                    if press.endTick.map({ $0 - clip.endTick > twoBars }) ?? true {
                        longPresses[position] = .init(trackName: track.name, startTick: press.startTick,
                                                      clipEndTick: clip.endTick, endTick: press.endTick)
                    }
                }
                result.longPresses += longPresses.values.sorted { $0.startTick < $1.startTick }

                // The clip grows to where its last note ends, not to the bar
                // line, so as to cover no more of the next clip than needed.
                let lastEnd = held.compactMap { ends[$0] }.max() ?? 0
                let grows = lastEnd > clip.endTick
                let lengthTicks = max(lastEnd, clip.endTick) - clip.startTick
                // What a trim or split hid stays unheard where the clip grows.
                let revealed = visible.upperBound..<max(visible.upperBound, clip.contentOffsetTicks + lengthTicks)
                var notes: [MIDINote] = []
                for (index, note) in clip.notes.enumerated() where !revealed.contains(note.startTick) {
                    var note = note
                    if let end = ends[index], grows || held.contains(index) {
                        note.lengthTicks = max(1, end - clip.timelineTick(ofContentTick: note.startTick))
                    }
                    notes.append(note)
                }
                // A release that also ends a press in a clip not converted
                // stays, or the pedal would hang there.
                let needed = Set(presses.compactMap { press -> Int? in
                    guard press.isHeldElsewhere, let release = press.release, release.clipID == clip.id else { return nil }
                    return release.eventIndex
                })
                let events = clip.events.enumerated().filter { index, event in
                    if revealed.contains(event.tick) { return false }
                    return !(event.isSustain && visible.contains(event.tick)) || needed.contains(index)
                }.map(\.element)

                if !held.isEmpty || clip.events.contains(where: { $0.isSustain && visible.contains($0.tick) }) {
                    hasPedal = true
                }
                guard notes != clip.notes || events != clip.events else { continue }
                result.changes.append(.init(track: track, clip: clip, notes: notes, events: events, lengthTicks: lengthTicks))
                result.noteCount += held.count
                if grows { result.grownClipCount += 1 }
            }
        }
        return hasPedal && !result.changes.isEmpty ? result : nil
    }

    /// Writes the conversion into the clips, as one undo step.
    func applySustainConversion(_ conversion: SustainConversion) {
        beginClipEdit()
        for change in conversion.changes {
            // The piano roll's selection counts the notes, which may be fewer.
            if pianoRoll.clip === change.clip, change.notes.count != change.clip.notes.count {
                pianoRoll.selection = []
            }
            change.clip.notes = change.notes
            change.clip.events = change.events
            change.clip.lengthTicks = change.lengthTicks
        }
        endClipEdit()
        audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
    }

    /// Explains the command and asks, warns of a pedal held for long, then
    /// writes the pedal of the selected clips into their notes.
    public func applySustainToNotes(trackId: UUID, clipId: UUID) {
        guard !audioEngine.isRecording else { return }
        let clipCount = midiMenuTargets(trackId: trackId, clipId: clipId).count
        guard clipCount > 0 else { return }
        guard let conversion = sustainConversion() else {
            let alert = NSAlert()
            alert.messageText = String(localized: "No sustain pedal in the selected clips")
            alert.informativeText = String(localized: "The selected MIDI clips have no sustain (CC 064) to apply to the notes.")
            alert.runModal()
            return
        }
        guard confirmSustainConversion(conversion, clipCount: clipCount),
              conversion.longPresses.isEmpty || confirmLongPedal(conversion.longPresses),
              // Again: a command from outside may have come during the dialogs.
              !audioEngine.isRecording, let current = sustainConversion() else { return }
        applySustainConversion(current)
    }

    private func confirmSustainConversion(_ conversion: SustainConversion, clipCount: Int) -> Bool {
        let alert = NSAlert()
        alert.messageText = String(localized: "Apply the sustain pedal to the notes?")
        alert.informativeText = [
            String(localized: "Notes sounding while the pedal is down are lengthened to where the pedal is released."),
            String(localized: "• When the same note sounds again, the earlier one ends there.\n• If a note runs past its clip, the clip is lengthened to hold it.\n• The sustain (CC 064) of the selected clips is then deleted.\n• Values of 64 and up count as down. Half-pedal detail is lost."),
            String(localized: "Selected clips: \(clipCount)\nNotes that change length: \(conversion.noteCount)\nClips that get longer: \(conversion.grownClipCount)")
        ].joined(separator: "\n\n")
        alert.addButton(withTitle: String(localized: "Apply"))
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func confirmLongPedal(_ presses: [SustainConversion.LongPress]) -> Bool {
        let shown = 6
        var lines = presses.prefix(shown).map { press -> String in
            let position = ControlUnits.bbtText(ticks: Double(press.startTick), in: self)
            guard let end = press.endTick else {
                return String(localized: "• \(press.trackName): from \(position), never released")
            }
            let bars = String(format: "%.1f", Double(end - press.clipEndTick) / Double(tempoMap.meter(atTick: press.clipEndTick).ticksPerBar))
            return String(localized: "• \(press.trackName): from \(position), released \(bars) bars after the clip")
        }
        if presses.count > shown {
            lines.append(String(localized: "and \(presses.count - shown) more"))
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "The pedal is not released within two bars after the clip")
        alert.informativeText = [
            lines.joined(separator: "\n"),
            String(localized: "If you apply it, the notes there become very long and may overlap in a blur. Where the pedal is never released, they last to the end of the clip."),
            String(localized: "Apply anyway?")
        ].joined(separator: "\n\n")
        alert.addButton(withTitle: String(localized: "Apply"))
        alert.addButton(withTitle: String(localized: "Don't Apply")).keyEquivalent = "\u{1b}"
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// The layer order Bring to Top gives each track of the menu targets, for
    /// the tracks where it changes; the clicked clip ends on top (as for
    /// audio clips).
    private func raisedMIDIOrders(clipId: UUID) -> [(track: AudioTrack, ids: [UUID])] {
        let targets = Set(selectedMIDIClips.map(\.clip.id)).union([clipId])
        return tracks.compactMap { track in
            let ids = track.midiClips.map(\.id)
            let raised = ClipLayering.raising(targets, primary: clipId, in: ids)
            return raised == ids ? nil : (track, raised)
        }
    }

    /// Asked for a menu, whose clip is already selected.
    public func canBringMIDIClipsToTop(clipId: UUID) -> Bool {
        !raisedMIDIOrders(clipId: clipId).isEmpty
    }

    /// Puts the clips above all others on their tracks, the clicked one on
    /// top, as one undo step. Only the drawing and clicking order changes:
    /// overlapping MIDI clips all sound.
    public func bringMIDIClipsToTop(trackId: UUID, clipId: UUID) {
        guard !audioEngine.isRecording, !midiMenuTargets(trackId: trackId, clipId: clipId).isEmpty else { return }
        let orders = raisedMIDIOrders(clipId: clipId)
        guard !orders.isEmpty else { return }
        beginClipEdit()
        for (track, ids) in orders {
            track.reorderMIDIClips(ids)
        }
        endClipEdit()
        audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
    }

    /// The MIDI clips under `clipId` that others hide completely, topmost first.
    public func hiddenMIDIClips(under clipId: UUID, on track: AudioTrack) -> [MIDIClip] {
        ClipLayering.hiddenClips(ClipLayering.spans(for: track.midiClips), under: clipId)
            .compactMap { id in track.midiClips.first { $0.id == id } }
    }

    /// Selects a hidden MIDI clip and puts it on top.
    public func bringHiddenMIDIClipToTop(trackId: UUID, clipId: UUID) {
        guard !audioEngine.isRecording else { return }
        selectMIDIClip(trackId: trackId, clipId: clipId)
        bringMIDIClipsToTop(trackId: trackId, clipId: clipId)
    }

    public func deleteMIDIClips(trackId: UUID, clipId: UUID) {
        let targets = midiMenuTargets(trackId: trackId, clipId: clipId)
        guard !targets.isEmpty else { return }
        beginClipEdit()
        for (track, clip) in targets {
            track.removeMIDIClip(id: clip.id)
        }
        endClipEdit()
        audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
    }

    /// Removes the selected MIDI clips (part of a clip edit already begun).
    func removeSelectedMIDIClips() {
        for (track, clip) in selectedMIDIClips {
            track.removeMIDIClip(id: clip.id)
        }
    }

    // MARK: Clipboard

    /// Puts the selected MIDI clips on the MIDI clipboard (emptied when none
    /// is selected, so a paste never brings back an older copy).
    func copySelectedMIDIClips() {
        let lanes = visibleTracks
        let copied = selectedMIDIClips.compactMap { item -> (index: Int, clip: MIDIClip)? in
            lanes.firstIndex(where: { $0 === item.track }).map { ($0, item.clip) }
        }
        let origin = copied.map(\.clip.startTick).min() ?? 0
        let topIndex = copied.map(\.index).min() ?? 0
        midiClipboard = copied.map { item in
            MIDIClipboardClip(
                lengthTicks: item.clip.lengthTicks,
                contentOffsetTicks: item.clip.contentOffsetTicks,
                isMuted: item.clip.isMuted,
                notes: item.clip.notes,
                events: item.clip.events,
                tickOffset: item.clip.startTick - origin,
                trackOffset: item.index - topIndex
            )
        }
    }

    /// Pastes the MIDI clipboard at the playhead, the block's top track on
    /// lane `baseIndex`; clips for an audio track are left out (part of a
    /// clip edit already begun).
    func pasteMIDIClipboard(lanes: [AudioTrack], baseIndex: Int) {
        guard !lanes.isEmpty else { return }
        let pasteTick = tempoMap.tick(atSeconds: audioEngine.currentTime)
        for item in midiClipboard {
            let track = lanes[min(lanes.count - 1, baseIndex + item.trackOffset)]
            guard track.kind == .instrument else { continue }
            let clip = MIDIClip(
                startTick: pasteTick + item.tickOffset,
                lengthTicks: item.lengthTicks,
                contentOffsetTicks: item.contentOffsetTicks,
                isMuted: item.isMuted,
                notes: item.notes,
                events: item.events
            )
            track.restoreMIDIClip(clip)
            track.selectedMIDIClipIDs.insert(clip.id)
        }
    }
}
