import Foundation

extension ProjectState {
    /// Not while the clips' sound must stay as it is either. The plug-in's
    /// window closes when this becomes false.
    var canEditWithARA: Bool {
        !audioEngine.isRecording && !audioEngine.isRecordingLocked && !audioEngine.isRecordPass
            && !isExportingMasterMix && !isOptimizingRecordings
    }

    /// Opens the clip in the plug-in's window.
    func editWithARA(_ plugin: ARAPlugin, trackId: UUID, clipId: UUID) {
        guard canEditWithARA, let track = tracks.first(where: { $0.id == trackId }),
              let clip = track.clips.first(where: { $0.id == clipId }) else { return }
        cancelStripSilence()
        closeClipPitch()
        selectForMenu(trackId: trackId, clipId: clipId)
        do {
            try ARAClipEditor.shared.open(clip, on: track, plugin: plugin, in: self)
        } catch {
            presentProjectError(error.localizedDescription)
        }
    }

    /// One undo step. Nil: the clips play their recordings again.
    func setARAEdit(_ edit: ClipARAEdit?, of clips: [AudioClip]) {
        let clips = clips.filter { $0.tempo?.ara != edit }
        guard canEditWithARA, !clips.isEmpty else { return }
        beginClipEdit()
        for clip in clips {
            var tempo = clip.tempo ?? recordedTempo(of: clip, at: tempoMap)
            tempo.ara = edit
            clip.tempo = tempo
        }
        endClipEdit()
        audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
    }

    func removeARAEdits(trackId: UUID, clipId: UUID) {
        setARAEdit(nil, of: menuTargets(trackId: trackId, clipId: clipId).map(\.clip))
    }

    /// From the settings. Turned on again, clips whose edited sound was
    /// missing get it back.
    func setUsesARA(_ isOn: Bool) {
        guard isOn != ARAClipHost.isOn else { return }
        ARAClipHost.isOn = isOn
        audioEngine.araTempoBridge.settingChanged()
        guard isOn, isProjectOpen, !audioEngine.isPlaying, canEditWithARA else { return }
        settleARAClips()
        audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
    }
}
