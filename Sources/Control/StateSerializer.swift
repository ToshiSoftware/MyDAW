import Foundation

/// The project as JSON for `project.get_state` and the list commands
/// (docs/AI_CONTROL_PLAN_en.md §7). The summary is kept small so an AI can
/// read the whole project in few tokens; `full` adds clips and plug-ins.
@MainActor
enum StateSerializer {
    static func state(_ state: ProjectState, full: Bool) -> [String: Any] {
        let engine = state.audioEngine
        var result: [String: Any] = [
            "projectOpen": state.isProjectOpen,
            "transport": transport(state),
        ]
        guard state.isProjectOpen else { return result }

        var project: [String: Any] = [
            "name": state.openProjectName as Any,
            "path": state.currentProjectURL?.path as Any,
            "bpm": engine.tempoMap.startBPM,
            "meter": engine.tempoMap.startMeter.text,
            "sampleRate": engine.deviceSampleRate,
            "metronome": engine.metronomeEnabled,
        ]
        // Only when the song has more than the start's; see project.get_tempo_map.
        if !engine.tempoMap.isConstant { project["tempoMap"] = SettingsCommands.tempoMapJSON(state) }
        var songRange: [String: Any] = [:]
        if let start = state.songStartTime { songRange["start"] = ControlUnits.positionJSON(seconds: start, in: state) }
        if let end = state.songEndTime { songRange["end"] = ControlUnits.positionJSON(seconds: end, in: state) }
        project["songRange"] = songRange
        // Null when the project has no chord track.
        project["chords"] = state.chordTrack == nil ? NSNull() : ChordCommands.chordsJSON(state)
        project["punch"] = [
            "enabled": state.punchRange.enabled,
            "repeat": state.punchRange.repeats,
            "start": ControlUnits.positionJSON(ticks: Int(saturating: state.punchRange.startBeat * Double(MIDITiming.ticksPerBeat)), in: state),
            "end": ControlUnits.positionJSON(ticks: Int(saturating: state.punchRange.endBeat * Double(MIDITiming.ticksPerBeat)), in: state),
        ]
        result["project"] = project

        let folders = ControlReferences.folders(state)
        result["folders"] = folders.enumerated().map { index, folder in
            [
                "index": index + 1,
                "id": folder.id.uuidString,
                "name": folder.name,
                "group": folder.isGroup,
                "open": folder.isOpen,
                "mute": folder.isMuted,
                "solo": folder.isSoloed,
            ] as [String: Any]
        }
        result["tracks"] = ControlReferences.arrangerTracks(state).enumerated().map { index, track in
            self.track(track, index: index + 1, in: state, full: full)
        }
        result["buses"] = state.tracks.filter { $0.kind == .bus }.map { track in
            self.track(track, index: nil, in: state, full: full)
        }
        result["fx"] = state.fxChannels.enumerated().map { index, channel in
            var entry: [String: Any] = [
                "index": index + 1,
                "id": channel.id.uuidString,
                "name": channel.name,
                "volumeDB": ControlUnits.decibels(channel.volume),
                "pan": pan(channel.pan),
                "mute": channel.isMuted,
                "solo": channel.isSoloed,
            ]
            entry["inserts"] = plugins(channel.plugins, full: full)
            return entry
        }
        result["master"] = [
            "volumeDB": ControlUnits.decibels(engine.masterVolume),
            "inserts": plugins(state.masterPlugins, full: full),
        ] as [String: Any]
        return result
    }

    static func transport(_ state: ProjectState) -> [String: Any] {
        let engine = state.audioEngine
        return [
            "playing": engine.isPlaying || engine.isStartingPlayback,
            "recording": engine.isRecording || engine.isRecordPass,
            "position": ControlUnits.positionJSON(seconds: engine.currentTime, in: state),
        ]
    }

    static func track(_ track: AudioTrack, index: Int?, in state: ProjectState, full: Bool) -> [String: Any] {
        var entry: [String: Any] = [
            "id": track.id.uuidString,
            "name": track.name,
            "kind": track.kind.rawValue,
            "volumeDB": ControlUnits.decibels(track.volume),
            "pan": pan(track.pan),
            "mute": track.isMuted,
            "solo": track.isSoloed,
            "output": outputName(track, in: state),
        ]
        if let index { entry["index"] = index }
        if track.kind == .audio {
            entry["channels"] = track.channelMode == .mono ? "mono" : "stereo"
            entry["input"] = track.inputChannelIndex + 1
            if !state.audioEngine.hasInput(for: track) { entry["inputMissing"] = true }
            entry["recordArmed"] = track.isRecordArmed
            entry["inputMonitor"] = track.isInputMonitoring
            entry["clips"] = track.clips.count
            if track.hasTakes {
                var takes: [String: Any] = ["numbers": state.takes(of: track).map(\.takeNumber)]
                if let armed = track.armedTake { takes["recordArmed"] = armed.takeNumber }
                if let soloed = track.soloedTake { takes["solo"] = soloed.takeNumber }
                entry["takes"] = takes
            }
        }
        if track.kind == .instrument {
            entry["instrument"] = track.instrument?.name as Any
            entry["recordArmed"] = track.isRecordArmed
            entry["midiClips"] = track.midiClips.count
        }
        if let folderID = track.folderID,
           let folder = ControlReferences.folders(state).first(where: { $0.id == folderID }) {
            entry["folder"] = folder.name
            if folder.isGroup, track.kind == .audio { entry["group"] = true }
        }
        if track.isMutedByFolder { entry["mutedByFolder"] = true }
        if track.isVolumeAutomationEnabled { entry["volumeAutomation"] = true }
        entry["inserts"] = plugins(track.plugins, full: full)

        var sends: [String: Any] = [:]
        for send in track.fxSends where send.enabled {
            guard let channel = state.fxChannels.first(where: { $0.id == send.fxChannelID }) else { continue }
            sends[channel.name] = ControlUnits.decibels(send.level)
        }
        if !sends.isEmpty { entry["sends"] = sends }

        if let range = contentRange(track, in: state) {
            entry["range"] = [
                "start": ControlUnits.positionJSON(seconds: range.lowerBound, in: state),
                "end": ControlUnits.positionJSON(seconds: range.upperBound, in: state),
            ]
        }
        if full {
            entry["clipList"] = track.clips.enumerated().map { index, clip in audioClip(clip, index: index + 1, in: state) }
            entry["midiClipList"] = track.midiClips.enumerated().map { index, clip in midiClip(clip, index: index + 1, in: state) }
        }
        return entry
    }

    static func audioClip(_ clip: AudioClip, index: Int, in state: ProjectState) -> [String: Any] {
        var entry: [String: Any] = [
            "index": index,
            "id": clip.id.uuidString,
            "start": ControlUnits.positionJSON(seconds: clip.startTime, in: state),
            "end": ControlUnits.positionJSON(seconds: clip.startTime + clip.duration, in: state),
            "lengthSec": (clip.duration * 1000).rounded() / 1000,
            "gainDB": clip.gainDB,
            "mute": clip.isMuted,
            "fadeInSec": clip.fadeInDuration,
            "fadeOutSec": clip.fadeOutDuration,
            "file": clip.fileURL.lastPathComponent,
        ]
        if let take = clip.sourceTakeNumber { entry["sourceTake"] = take }
        entry["followsTempo"] = clip.followsTempo
        if clip.tempo?.isStretched == true { entry["stretched"] = true }
        if let pitch = clip.tempo?.pitch {
            entry["pitchSemitones"] = Double(pitch.cents) / 100
            entry["keepsFormants"] = pitch.keepsFormants
        }
        // By hand, in a plug-in's window: no command changes that.
        if let edit = clip.tempo?.ara { entry["editedWith"] = ARAPlugin.named(edit.plugin)?.name ?? edit.plugin }
        return entry
    }

    static func midiClip(_ clip: MIDIClip, index: Int, in state: ProjectState) -> [String: Any] {
        [
            "index": index,
            "id": clip.id.uuidString,
            "start": ControlUnits.positionJSON(ticks: clip.startTick, in: state),
            "end": ControlUnits.positionJSON(ticks: clip.startTick + clip.lengthTicks, in: state),
            "lengthTicks": clip.lengthTicks,
            "mute": clip.isMuted,
            "notes": clip.notes.count,
        ]
    }

    /// Names in the summary; slot, ID, format and on/off in full.
    static func plugins(_ plugins: [TrackPluginDescriptor], full: Bool) -> [Any] {
        plugins.enumerated().map { index, plugin in
            guard full else { return plugin.enabled ? plugin.name : "\(plugin.name) (off)" }
            return [
                "slot": index + 1,
                "id": plugin.id.uuidString,
                "name": plugin.name,
                "format": plugin.kind == .vst3 ? "VST3" : "AU",
                "enabled": plugin.enabled,
            ] as [String: Any]
        }
    }

    static func pan(_ value: Float) -> Double {
        (Double(value) * 1000).rounded() / 10
    }

    static func outputName(_ track: AudioTrack, in state: ProjectState) -> String {
        guard let id = track.outputDestinationID,
              let destination = state.tracks.first(where: { $0.id == id }) else { return "MASTER" }
        return destination.name
    }

    /// From the first clip's start to the last clip's end, in seconds.
    static func contentRange(_ track: AudioTrack, in state: ProjectState) -> ClosedRange<Double>? {
        var ranges = track.clips.map { $0.startTime...($0.startTime + $0.duration) }
        ranges += track.midiClips.map {
            ControlUnits.seconds(ticks: Double($0.startTick), in: state)...ControlUnits.seconds(ticks: Double($0.startTick + $0.lengthTicks), in: state)
        }
        guard let first = ranges.map(\.lowerBound).min(), let last = ranges.map(\.upperBound).max() else { return nil }
        return first...last
    }
}
