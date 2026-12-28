import Foundation
import AppKit

// MARK: - Group folders

/// A group folder's audio tracks (the microphones of a drum kit, say) are
/// meant to be edited, recorded and comped as one (docs/FOLDER_GROUP_PLAN_en.md).
/// They always have the same set of takes, so a take has a counterpart with
/// its number on each of them. Clips carry no mark: counterparts are found by
/// their place. Instrument tracks may be in the folder but are not part of
/// the group.
extension ProjectState {
    /// Clips whose edges are at most this far apart (in seconds) go together.
    static let groupClipTolerance = 0.001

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
        return true
    }

    /// Whether the clips of the tracks that have any lie at the same places.
    func areClipsAligned(_ tracks: [AudioTrack]) -> Bool {
        let layouts = tracks.map { track in
            track.clips.map { (start: $0.startTime, end: $0.startTime + $0.duration) }
                .sorted { ($0.start, $0.end) < ($1.start, $1.end) }
        }.filter { !$0.isEmpty }
        guard let first = layouts.first else { return true }
        return layouts.dropFirst().allSatisfy { layout in
            layout.count == first.count && zip(layout, first).allSatisfy {
                abs($0.start - $1.start) <= Self.groupClipTolerance && abs($0.end - $1.end) <= Self.groupClipTolerance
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
        guard areClipsAligned(audioTracks(in: folder)) || askToContinue(
            String(localized: "The clips in “\(folder.name)” are not aligned."),
            detail: String(localized: "Only clips that start and end at the same time on the tracks are edited together. The others are edited on their own."),
            button: String(localized: "Make Group")
        ) else { return }
        setGroup(true, for: folder)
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
        if track.hasTakes, groupFolder(of: track) != nil {
            return askToContinue(
                String(localized: "Take “\(track.name)” out of the group?"),
                detail: Self.noReturnDetail,
                button: String(localized: "Take Out")
            )
        }
        if let folder = folder(withID: folderID), folder.isGroup, !groupTakeNumbers(of: folder).isEmpty {
            return askToContinue(
                String(localized: "Put “\(track.name)” in the group “\(folder.name)”?"),
                detail: String(localized: "The track gets the same takes as the group's other tracks, empty. Its clips stay on the track. Take mode cannot be turned off again."),
                button: String(localized: "Put In")
            )
        }
        return true
    }

    /// Gives an audio track that has just come into a group (moved or new)
    /// empty takes with the numbers the group's other tracks have.
    func matchTakesToGroup(_ track: AudioTrack) {
        guard track.kind == .audio, !track.hasTakes, let folder = groupFolder(of: track),
              let other = audioTracks(in: folder).first(where: { $0 !== track }), other.hasTakes else { return }
        // Recording goes to a take from now on.
        if !audioEngine.isRecordingLocked { track.setArmedTake(nil) }
        track.areTakesShown = other.areTakesShown
        insertTakes(takeNumbers(of: other).map { AudioTrack(takeNumber: $0, of: track) }, of: track)
        applyFolderStates()
        audioEngine.syncTracks(tracks, fxChannels: fxChannels)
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
