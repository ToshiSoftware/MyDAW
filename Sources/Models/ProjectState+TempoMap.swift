import AppKit
import Foundation

/// Tempo and time signature changes within the song (the tempo track under
/// the ruler). Every change is one Undo step. What sits on the beats moves
/// with them: MIDI, chords, the punch and song range do so by themselves, as
/// they are kept in beats; what is kept in seconds is moved here.
extension ProjectState {
    /// Not while the transport runs: the clicks, the MIDI and the clips
    /// already handed to the players would keep the old tempo.
    var canEditTempoMap: Bool {
        !audioEngine.isPlaying && !audioEngine.isRecording && !audioEngine.isRecordingLocked
    }

    private var hasAudioClips: Bool { tracks.contains { !$0.clips.isEmpty } }

    /// Changes the song's tempos and time signatures. Without `audioMoves` it
    /// asks once per project what audio clips do; false when that was
    /// cancelled.
    @discardableResult
    func changeTempoMap(to new: TempoMap, audioMoves: Bool? = nil) -> Bool {
        let old = tempoMap
        guard canEditTempoMap, new != old else { return false }
        if new.tempos != old.tempos, audioMoves == nil, audioFollowsTempo == nil, hasAudioClips {
            guard let follows = askAudioFollowsTempo() else { return false }
            audioFollowsTempo = follows
        }
        beginClipEdit()
        audioEngine.tempoMap = new
        if new.tempos != old.tempos {
            keepOnBeats(from: old, to: new, audioMoves: audioMoves ?? audioFollowsTempo ?? false)
        }
        endClipEdit()
        audioEngine.syncTracks(tracks, fxChannels: fxChannels)
        return true
    }

    private func keepOnBeats(from old: TempoMap, to new: TempoMap, audioMoves: Bool) {
        let moved = { (time: Double) in new.seconds(atTick: old.ticks(atSeconds: time)) }
        let movedPoints = { (points: [VolumeAutomationPoint]) in
            points.map { point in
                var point = point
                point.time = moved(point.time)
                return point
            }
        }
        for track in tracks {
            let isAudio = track.kind == .audio || track.kind == .take
            guard !isAudio || audioMoves else { continue }
            for clip in track.clips {
                clip.startTime = moved(clip.startTime)
            }
            if !track.volumeAutomation.isEmpty {
                track.volumeAutomation = movedPoints(track.volumeAutomation)
            }
        }
        let master = audioEngine.masterAutomation
        if !master.volumeAutomation.isEmpty {
            master.volumeAutomation = movedPoints(master.volumeAutomation)
            audioEngine.updateMasterVolumeAutomation()
        }
        keepView(from: old, to: new)
    }

    /// The playhead and the left edge of the screen stay at their bar and beat.
    func keepView(from old: TempoMap, to new: TempoMap) {
        audioEngine.currentTime = max(0, new.seconds(atTick: old.ticks(atSeconds: audioEngine.currentTime)))
        timelineScrollTime = max(0, new.seconds(atTick: old.ticks(atSeconds: timelineScrollTime)))
    }

    /// True: move with the bars; false: stay; nil: cancelled.
    private func askAudioFollowsTempo() -> Bool? {
        let alert = NSAlert()
        alert.messageText = String(localized: "What should audio clips do when the tempo changes?")
        alert.informativeText = String(localized: "MIDI always follows the tempo. Audio clips can stay where they are, or their starts can move with the bars. The recorded sound keeps its speed either way. You can change this later by right-clicking the tempo track.")
        alert.addButton(withTitle: String(localized: "Stay in Place"))
        alert.addButton(withTitle: String(localized: "Move with the Bars"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        switch alert.runModal() {
        case .alertFirstButtonReturn: return false
        case .alertSecondButtonReturn: return true
        default: return nil
        }
    }

    // MARK: From a MIDI file

    static func areSameTempos(_ a: [TempoPoint], _ b: [TempoPoint]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { $0.tick == $1.tick && !$1.isGradual && abs($0.bpm - $1.bpm) <= 0.005 }
    }

    /// Takes over a MIDI file's tempos and time signatures (nil: keep the
    /// project's). One tempo for another is as typing it: nothing kept in
    /// seconds moves.
    func adopt(tempos: [TempoPoint]?, meters: [MeterChange]?, audioMoves: Bool? = nil) {
        let map = tempoMap
        let new = TempoMap(tempos: tempos ?? map.tempos, meters: meters ?? map.meters)
        if new.isConstant, map.isConstant {
            audioEngine.commitBPM(new.startBPM)
            audioEngine.commitMeter(new.startMeter)
        } else {
            changeTempoMap(to: new, audioMoves: audioMoves)
        }
    }

    // MARK: Tempos

    /// Sets the tempo at `tick`: a new point, or the one already there.
    @discardableResult
    func setTempo(_ bpm: Double, atTick tick: Int, isGradual: Bool? = nil, audioMoves: Bool? = nil) -> Bool {
        var tempos = tempoMap.tempos
        if let index = tempos.firstIndex(where: { $0.tick == tick }) {
            tempos[index].bpm = TempoMap.clampedBPM(bpm)
            if let isGradual { tempos[index].isGradual = isGradual }
        } else {
            tempos.append(TempoPoint(tick: tick, bpm: bpm, isGradual: isGradual ?? false))
        }
        return changeTempoMap(to: TempoMap(tempos: tempos, meters: tempoMap.meters), audioMoves: audioMoves)
    }

    /// Moves a point in time and value, kept between its neighbours. The
    /// song's first point stays at the start.
    func movedTempo(index: Int, toTick tick: Int, bpm: Double, in map: TempoMap) -> TempoMap {
        var tempos = map.tempos
        guard tempos.indices.contains(index) else { return map }
        let gap = MIDITiming.ticksPerBeat / 4
        if index > 0 {
            var tick = max(tick, tempos[index - 1].tick + gap)
            if index + 1 < tempos.count { tick = min(tick, tempos[index + 1].tick - gap) }
            tempos[index].tick = max(tempos[index - 1].tick + 1, tick)
        }
        tempos[index].bpm = TempoMap.clampedBPM(bpm)
        return TempoMap(tempos: tempos, meters: map.meters)
    }

    func deleteTempo(atTick tick: Int, audioMoves: Bool? = nil) {
        guard tick > 0 else { return }
        changeTempoMap(to: TempoMap(tempos: tempoMap.tempos.filter { $0.tick != tick }, meters: tempoMap.meters), audioMoves: audioMoves)
    }

    /// The transport bar's tempo: that of the section the playhead is in.
    func setTempoAtPlayhead(_ bpm: Double) {
        let map = tempoMap
        if map.hasOneTempo {
            audioEngine.commitBPM(bpm)
        } else {
            setTempo(bpm, atTick: map.tempoPoint(atTick: map.tick(atSeconds: audioEngine.currentTime)).tick)
        }
    }

    // MARK: Time signatures

    @discardableResult
    func setMeter(_ meter: MusicalMeter, atBar bar: Int) -> Bool {
        let meters = tempoMap.meters.filter { $0.bar != bar } + [MeterChange(bar: bar, meter: meter)]
        return changeTempoMap(to: TempoMap(tempos: tempoMap.tempos, meters: meters))
    }

    func deleteMeter(atBar bar: Int) {
        guard bar > 0 else { return }
        var meters = tempoMap.meters
        guard let index = meters.firstIndex(where: { $0.bar == bar }) else { return }
        meters.remove(at: index)
        // The way back from it (4/4 after one bar of 7/8) is no change now.
        if meters.indices.contains(index), meters[index].meter == meters[index - 1].meter { meters.remove(at: index) }
        changeTempoMap(to: TempoMap(tempos: tempoMap.tempos, meters: meters))
    }

    /// The transport bar's time signature: that of the section the playhead
    /// is in.
    func setMeterAtPlayhead(_ meter: MusicalMeter) {
        let map = tempoMap
        if map.meters.count == 1 {
            audioEngine.commitMeter(meter)
        } else {
            setMeter(meter, atBar: map.meterChange(atTick: map.tick(atSeconds: audioEngine.currentTime)).bar)
        }
    }

    // MARK: Asking

    static func tempoText(_ bpm: Double) -> String {
        let rounded = (bpm * 100).rounded() / 100
        return rounded == rounded.rounded() ? String(format: "%.0f", rounded) : String(format: "%g", rounded)
    }

    /// Asks for a tempo to put at `tick`.
    func askTempo(atTick tick: Int, isNew: Bool) {
        guard canEditTempoMap else { return }
        let map = tempoMap
        let here = map.bpm(atTick: Double(tick))
        let alert = NSAlert()
        alert.messageText = isNew ? String(localized: "Add a Tempo Change") : String(localized: "Tempo")
        let position = ControlUnits.bbtText(ticks: Double(tick), in: self)
        alert.informativeText = String(localized: "Tempo from \(position) on, in BPM (20–400)")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 90, height: 24))
        field.stringValue = Self.tempoText(here)
        field.alignment = .right
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "OK"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard let bpm = Double(text), TempoMap.bpmRange.contains(bpm) else {
            NSSound.beep()
            return
        }
        // Within a gradual change the new point carries it on.
        let section = map.tempoPoint(atTick: tick)
        setTempo(bpm, atTick: tick, isGradual: isNew ? section.isGradual : nil)
    }

    /// Asks for a time signature to put at the start of `bar`.
    func askMeter(atBar bar: Int, isNew: Bool) {
        guard canEditTempoMap else { return }
        let here = tempoMap.bar(bar).meter
        let alert = NSAlert()
        alert.messageText = isNew ? String(localized: "Add a Time Signature Change") : String(localized: "Time Signature")
        alert.informativeText = String(localized: "Time signature from bar \(bar + 1) on")
        let beats = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 70, height: 26))
        beats.addItems(withTitles: MusicalMeter.selectableBeatsPerBar.map(String.init))
        beats.selectItem(withTitle: String(here.beatsPerBar))
        let slash = NSTextField(labelWithString: "/")
        slash.frame = NSRect(x: 74, y: 4, width: 10, height: 18)
        let unit = NSPopUpButton(frame: NSRect(x: 86, y: 0, width: 64, height: 26))
        unit.addItems(withTitles: MusicalMeter.selectableBeatUnits.map(String.init))
        unit.selectItem(withTitle: String(here.beatUnit))
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 150, height: 26))
        [beats, slash, unit].forEach(box.addSubview)
        alert.accessoryView = box
        alert.addButton(withTitle: String(localized: "OK"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn,
              let beatsPerBar = beats.titleOfSelectedItem.flatMap({ Int($0) }),
              let beatUnit = unit.titleOfSelectedItem.flatMap({ Int($0) }) else { return }
        setMeter(MusicalMeter(beatsPerBar: beatsPerBar, beatUnit: beatUnit), atBar: bar)
    }
}
