import Foundation
import SwiftUI

// MARK: - External control: tracks, folders, mixer
//
// Versions of the UI's operations for external commands
// (docs/AI_CONTROL_PLAN_en.md §4.4): no dialogs, targets given explicitly,
// and the user's current track and selection left as they were.

extension ProjectState {
    /// Where a track goes: just before the arranger track `before` (in its
    /// folder), at the end of `folder`, or at the very end.
    func controlTrackPlace(before: AudioTrack?, folder: TrackFolder?) -> (index: Int, folder: TrackFolder?) {
        if let before, let index = rows.firstIndex(where: { $0.id == before.id }) {
            return (index, self.folder(withID: before.folderID))
        }
        if let folder, let header = rows.firstIndex(where: { $0.id == folder.id }) {
            let end = endOfFolderIndex(folder)
            return (max(end, header + 1), folder)
        }
        return (rows.count, nil)
    }

    /// Adds a track without making it the current one or opening any window.
    @discardableResult
    func controlAddTrack(
        kind: TrackKind,
        name: String?,
        mode: ChannelMode,
        instrument: TrackPluginDescriptor?,
        place: (index: Int, folder: TrackFolder?)
    ) -> AudioTrack {
        let previousCurrent = selectedTrackId
        let plugin = instrument?.newInstance()
        let trackName = name ?? plugin.map(Self.trackName(forInstrument:))
        let track = insertNewTrack(
            kind: kind,
            name: trackName,
            mode: mode,
            // Armed so a MIDI keyboard plays a new instrument right away, as
            // in the UI; audio tracks start unarmed.
            isArmed: kind == .instrument,
            instrument: plugin,
            at: place
        )
        if previousCurrent != nil, tracks.contains(where: { $0.id == previousCurrent }) {
            selectedTrackId = previousCurrent
        }
        return track
    }

    /// Replaces the instrument without opening its window.
    func controlSetInstrument(_ instrument: TrackPluginDescriptor?, for track: AudioTrack) {
        guard canChangeInstrument, track.kind == .instrument else { return }
        let oldName = track.instrument.map(Self.trackName(forInstrument:))
        let plugin = instrument?.newInstance()
        if let plugin, track.name == oldName || track.name.hasPrefix("Instrument ") {
            track.name = Self.trackName(forInstrument: plugin)
        }
        rows.removeAll { $0.track?.parentTrackID == track.id }
        if !tracks.contains(where: { $0.id == selectedTrackId }) { selectedTrackId = track.id }
        track.instrument = plugin
        audioEngine.syncTracks(tracks, fxChannels: fxChannels)
    }

    /// Adds a folder before the row `beforeRowID` (the end when nil).
    @discardableResult
    func controlAddFolder(name: String?, beforeRowID: UUID?) -> TrackFolder? {
        var index = rows.count
        if let beforeRowID {
            guard let row = rows.firstIndex(where: { $0.id == beforeRowID }),
                  rows[row].track?.folderID == nil else { return nil }
            index = row
        }
        insertNewFolder(at: index)
        guard case .folder(let folder) = rows[index] else { return nil }
        if let name, !name.isEmpty { folder.name = name }
        return folder
    }

    /// The copy `duplicateTrack` / `duplicateFolder` adds, without changing
    /// the current track.
    func controlDuplicateRow(id: UUID, withoutTakes: Bool = false) -> UUID? {
        let previousCurrent = selectedTrackId
        let before = Set(rows.map(\.id))
        if folder(withID: id) != nil {
            duplicateFolder(id: id, withoutTakes: withoutTakes)
        } else {
            duplicateTrack(id: id, withoutTakes: withoutTakes)
        }
        selectedTrackId = previousCurrent
        // The track or folder comes before its takes or tracks.
        guard let index = rows.firstIndex(where: { !before.contains($0.id) }) else { return nil }
        return rows[index].id
    }

    func controlSetMute(_ muted: Bool, for track: AudioTrack) {
        guard track.isMuted != muted else { return }
        toggleMute(for: track)
    }

    func controlSetSolo(_ soloed: Bool, for track: AudioTrack) {
        guard track.isSoloed != soloed else { return }
        toggleSolo(for: track)
    }

    func controlSetVolume(_ gain: Float, for track: AudioTrack) {
        track.volume = gain
        audioEngine.updateMixerLevels(tracks: tracks, fxChannels: fxChannels)
    }

    func controlSetPan(_ pan: Float, for track: AudioTrack) {
        track.pan = pan
        audioEngine.updateMixerLevels(tracks: tracks, fxChannels: fxChannels)
    }

    func controlUpdateFXChannel(_ channel: FXChannel, volume: Float?, pan: Float?, muted: Bool?, soloed: Bool?) {
        if let volume { channel.volume = volume }
        if let pan { channel.pan = pan }
        if let muted, channel.isMuted != muted { channel.isMuted = muted }
        if let soloed, channel.isSoloed != soloed { channel.isSoloed = soloed }
        updateMixerLevelsAfterTrackControlChange()
    }

    /// Adds an FX channel and returns it.
    func controlAddFXChannel(name: String?) -> FXChannel? {
        let before = Set(fxChannels.map(\.id))
        addFXChannel()
        guard let channel = fxChannels.first(where: { !before.contains($0.id) }) else { return nil }
        if let name { renameFXChannel(id: channel.id, to: name) }
        return channel
    }

    /// Adds a bus and returns it.
    func controlAddBus(name: String?) -> AudioTrack? {
        let before = Set(tracks.map(\.id))
        addBus()
        guard let bus = tracks.first(where: { !before.contains($0.id) }) else { return nil }
        if let name, !name.trimmingCharacters(in: .whitespaces).isEmpty { bus.name = name }
        return bus
    }

    /// clip.import_audio: as a dropped file, without dialogs or selection.
    /// The file is copied (or converted) into Recordings; one Undo step.
    func controlImportAudio(_ url: URL, into track: AudioTrack, at startTime: Double) throws -> AudioClip {
        let targetSampleRate = audioEngine.hardwareSampleRate
        let managedURL: URL
        do {
            managedURL = try ClipAudioProcessing.is24BitPCM(url, sampleRate: targetSampleRate)
                ? managedRecordingURL(for: url)
                : convertedRecordingURL(for: url, sampleRate: targetSampleRate)
        } catch {
            throw ControlError(.invalidParams, "Could not read the audio file: \(error.localizedDescription)", field: "path")
        }
        beginClipEdit()
        let clip = track.addClip(startTime: max(0, startTime), fileURL: managedURL)
        clip.loadMetadata()
        endClipEdit()
        audioEngine.syncTracks(tracks, fxChannels: fxChannels)
        return clip
    }

    /// The engine follows a changed automation line (as the UI's edits).
    func controlUpdateVolumeAutomation<Owner: VolumeAutomationOwner>(of owner: Owner) {
        if let track = owner as? AudioTrack {
            audioEngine.updateVolumeAutomation(of: track)
        } else {
            audioEngine.updateMasterVolumeAutomation()
        }
    }
}
