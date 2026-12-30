import AVFoundation
import Foundation
import SwiftUI

// MARK: - Takes

/// A take is a track of kind `.take` whose `parentTrackID` is its audio
/// track. It holds clips and nothing else: channel mode, colour, fader,
/// plug-ins and the rest are its track's, and the engine never sees it as a
/// channel. Its row follows the track's directly, in number order, and it is
/// in `tracks`, so undo, saving and the clean-up of unused recordings cover
/// its clips like any others.
extension ProjectState {
    /// Take numbers run from 1 to this.
    public static let maximumTakeNumber = 99
    /// Takes a track gets when its take mode is turned on.
    static let initialTakeCount = 2

    /// The track's takes in number order.
    public func takes(of track: AudioTrack) -> [AudioTrack] {
        guard track.kind == .audio else { return [] }
        return tracks.filter { $0.kind == .take && $0.parentTrackID == track.id }
    }

    /// The track a take belongs to.
    public func parentTrack(ofTake take: AudioTrack) -> AudioTrack? {
        guard take.kind == .take else { return nil }
        return tracks.first { $0.id == take.parentTrackID }
    }

    /// Take rows come and go only while stopped, as tracks are duplicated.
    public var canChangeTakes: Bool {
        !audioEngine.isPlaying && !audioEngine.isRecordingLocked
    }

    // MARK: Take mode

    /// Asks before turning take mode on, since it cannot be turned off.
    public func confirmTurnOnTakeMode(for track: AudioTrack) {
        guard canChangeTakes, track.kind == .audio, !track.hasTakes else { return }
        let alert = NSAlert()
        let group = groupFolder(of: track)
        alert.messageText = group.map { String(localized: "Turn on take mode for the group “\($0.name)”?") }
            ?? String(localized: "Turn on take mode for “\(track.name)”?")
        alert.informativeText = group != nil
            ? String(localized: "The clips of every track in the group move to take 01 and the tracks become empty. Take mode cannot be turned off again, and the undo history is cleared.")
            : String(localized: "The track's clips move to take 01 and the track becomes empty. Take mode cannot be turned off again, and the undo history is cleared.")
        alert.addButton(withTitle: String(localized: "Turn On"))
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        turnOnTakeMode(for: track)
    }

    /// Gives the track its first takes and moves its clips to take 01. Like
    /// the other take operations, on every audio track of a group folder.
    func turnOnTakeMode(for track: AudioTrack) {
        guard canChangeTakes, track.kind == .audio, !track.hasTakes else { return }
        clearSelection()
        for track in groupLanes(of: track) where !track.hasTakes {
            let takes = (1...Self.initialTakeCount).map { AudioTrack(takeNumber: $0, of: track) }
            takes[0].replaceClips(track.clips)
            track.clips.forEach { $0.sourceTakeNumber = nil }
            track.replaceClips([])
            // Recording goes to a take from now on.
            track.setArmedTake(nil)
            track.areTakesShown = true
            insertTakes(takes, of: track)
        }
        selectedTrackId = track.id
        // Undoing an earlier edit would bring the clips back on the track
        // while the take keeps them.
        clearClipEditHistory()
        audioEngine.syncTracks(tracks, fxChannels: fxChannels)
    }

    /// Shows or hides the track's takes. Hidden takes keep their clips and R
    /// but let go of their selection and S (see `releaseSelection`).
    public func toggleTakesShown(of track: AudioTrack) {
        guard track.hasTakes else { return }
        // The arranger draws from this object, not from the track.
        objectWillChange.send()
        let isShown = !track.areTakesShown
        let lanes = groupLanes(of: track)
        lanes.forEach { $0.areTakesShown = isShown }
        guard !isShown else { return }
        let hidden = lanes.flatMap(takes(of:))
        releaseSelection(ofHidden: hidden)
        if let current = hidden.first(where: { $0.id == selectedTrackId }) { selectedTrackId = current.parentTrackID }
    }

    // MARK: R and S

    /// R of a take: turns it on instead of any other take's, or off.
    public func toggleRecordArm(forTake take: AudioTrack) {
        guard !audioEngine.isRecordingLocked, let parent = parentTrack(ofTake: take) else { return }
        let isArmed = parent.armedTake !== take
        for take in groupLanes(of: take) {
            parentTrack(ofTake: take)?.setArmedTake(isArmed ? take : nil)
        }
        audioEngine.syncTracks(tracks, fxChannels: fxChannels)
    }

    /// S of a take: the take plays instead of the track, through the
    /// track's plug-ins and fader. Works while playing.
    public func toggleSolo(forTake take: AudioTrack) {
        guard let parent = parentTrack(ofTake: take) else { return }
        setSolo(parent.soloedTake !== take, forTake: take)
    }

    /// Sets S of a take, and of those with its number in a group folder.
    private func setSolo(_ isSoloed: Bool, forTake take: AudioTrack) {
        let lanes = groupLanes(of: take).compactMap { take in parentTrack(ofTake: take).map { ($0, take) } }
        for (parent, take) in lanes {
            parent.setSoloedTake(isSoloed ? take : nil)
        }
        audioEngine.updatePlayedClips(of: lanes.map(\.0))
    }

    /// After a recording: S of the recorded take goes on, so that playing
    /// back is what was just recorded. Not for a hidden take, whose S could
    /// not be seen.
    func soloRecordedTake(_ take: AudioTrack) {
        guard isTrackVisible(take), let parent = parentTrack(ofTake: take), parent.soloedTake !== take else { return }
        setSolo(true, forTake: take)
    }

    // MARK: Copying to the track

    /// Whether the selected range lies in `take` (in a group folder also in
    /// those with its number) and has anything to hear.
    public func canCopyToTrack(from take: AudioTrack) -> Bool {
        guard !audioEngine.isRecording, take.kind == .take,
              let selection = timeSelection, selection.end - selection.start >= 0.02 else { return false }
        let lanes = groupLanes(of: take)
        guard Set(selection.trackIDs) == Set(lanes.map(\.id)) else { return false }
        return lanes.contains { Self.hasSound(in: $0, from: selection.start, to: selection.end) }
    }

    /// Whether the range has an unmuted clip.
    static func hasSound(in take: AudioTrack, from start: Double, to end: Double) -> Bool {
        take.clips.contains { !$0.isMuted && $0.startTime < end && $0.startTime + $0.duration > start }
    }

    /// Copies the selected range of `take` to its track, on top of the clips
    /// there. The copy is independent of the take.
    public func copySelectedRangeToTrack(from take: AudioTrack) {
        guard canCopyToTrack(from: take), let selection = timeSelection else { return }
        do {
            try copyToTrack(from: take, start: selection.start, end: selection.end)
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "The range could not be copied to the track.")
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    /// The copy itself, one undo step (also used by external control). The
    /// take's clips are laid on the track as they are, cut to the range: they
    /// play the same files, so take and copy stay the same when the tempo
    /// changes and stretches them. Where the range is silent or fades, a
    /// silent clip below keeps older clips of the track from being heard. In
    /// a group folder each take with the same number is copied to its own
    /// track; one without sound there gives a silent clip. If one cannot be
    /// copied, none is.
    /// Returns the new clips on the track of `take`, bottom to top.
    @discardableResult
    func copyToTrack(from take: AudioTrack, start: Double, end: Double) throws -> [AudioClip] {
        var copies: [(take: AudioTrack, parent: AudioTrack, pieces: [AudioClip])] = []
        for lane in groupLanes(of: take) {
            guard let parent = parentTrack(ofTake: lane) else { continue }
            copies.append((lane, parent, try Self.heardPieces(of: lane, from: start, to: end)))
        }
        guard !copies.isEmpty else { return [] }

        // The same on every track of a group, so that the clips go together.
        let needsSilence = copies.contains { copy in
            copy.pieces.isEmpty
                || Self.hasSound(in: copy.parent, from: start, to: end) && !Self.fill(copy.pieces, from: start, to: end)
        }
        if needsSilence {
            let directory = audioEngine.recordingsDirectory
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = RecordingFileName.nextURL(in: directory, stem: "Silence")
            do {
                try Self.writeSilence(seconds: end - start, rate: audioEngine.hardwareSampleRate, to: file)
            } catch {
                try? FileManager.default.removeItem(at: file)
                throw error
            }
            for index in copies.indices {
                // Above silence a fade would now count as a crossfade.
                let spans = ClipLayering.spans(for: copies[index].pieces)
                for piece in copies[index].pieces {
                    let curves = (ClipLayering.resolvedCurve(spans, clip: piece.id, atStart: true),
                                  ClipLayering.resolvedCurve(spans, clip: piece.id, atStart: false))
                    if piece.fadeInDuration > 0 { piece.fadeInCurve = curves.0 }
                    if piece.fadeOutDuration > 0 { piece.fadeOutCurve = curves.1 }
                }
                let silence = AudioClip(startTime: start, fileURL: file)
                silence.loadMetadata()
                silence.setTrim(startTime: start, sourceStartTime: 0, duration: end - start)
                copies[index].pieces.insert(silence, at: 0)
            }
        }

        beginClipEdit()
        for copy in copies {
            for clip in copy.pieces {
                clip.sourceTakeNumber = copy.take.takeNumber
                copy.parent.restoreClip(clip)
            }
        }
        // The take's own hard cuts are copied as they are.
        endClipEdit(keepingSeamsWithin: copies.map(\.pieces))
        audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
        return copies.first { $0.take === take }?.pieces ?? []
    }

    /// Copies of the clips heard in the range, cut to it, in layer order.
    private static func heardPieces(of take: AudioTrack, from start: Double, to end: Double) throws -> [AudioClip] {
        let spans = ClipLayering.spans(for: take.clips)
        return try take.clips.compactMap { clip in
            guard !clip.isMuted, ClipLayering.segments(spans, clip: clip.id).contains(where: {
                $0.kind != .hidden && $0.start < end && $0.end > start
            }) else { return nil }
            // Playback leaves missing files out; a copy without them would
            // not be what the take holds.
            guard !clip.isFileMissing else {
                throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: clip.fileURL.path])
            }
            return clip.piece(from: start, to: end)
        }
    }

    /// Whether the clips are at full level all through the range, so nothing
    /// below them is heard.
    private static func fill(_ clips: [AudioClip], from start: Double, to end: Double) -> Bool {
        let tolerance = 0.0001
        var reached = start
        for clip in clips.sorted(by: { $0.startTime + $0.fadeInDuration < $1.startTime + $1.fadeInDuration }) {
            guard clip.startTime + clip.fadeInDuration <= reached + tolerance else { return false }
            reached = max(reached, clip.startTime + clip.duration - clip.fadeOutDuration)
        }
        return reached >= end - tolerance
    }

    private static func writeSilence(seconds: Double, rate: Double, to url: URL) throws {
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 65_536),
              let samples = buffer.floatChannelData else { throw CocoaError(.fileWriteUnknown) }
        samples[0].update(repeating: 0, count: Int(buffer.frameCapacity))
        // One frame more, so rounding never leaves the file too short.
        var left = Int64(saturating: (seconds * rate).rounded(.up)) + 1
        while left > 0 {
            buffer.frameLength = AVAudioFrameCount(min(left, Int64(buffer.frameCapacity)))
            try file.write(from: buffer)
            left -= Int64(buffer.frameLength)
        }
    }

    /// A clip that moves from `source` to `destination` shows the take it
    /// came from while it is on a track.
    static func updateSourceTake(of clip: AudioClip, from source: AudioTrack, to destination: AudioTrack) {
        if destination.kind == .take {
            clip.sourceTakeNumber = nil
        } else if source.kind == .take {
            clip.sourceTakeNumber = source.takeNumber
        }
    }

    /// A clip that sounds like the range of `take`. An unedited part of one
    /// clip plays from the same file; anything else (gain, fades, overlaps,
    /// gaps) is written to a new file in `directory`.
    static func makeClip(
        from take: AudioTrack, start: Double, end: Double, rate: Double, directory: URL, name: String,
        prefix: String = "Copy_"
    ) throws -> AudioClip {
        // Playback leaves missing files out; a copy without them would not
        // be what the take holds.
        let spans = ClipLayering.spans(for: take.clips)
        for clip in take.clips where !clip.isMuted && clip.isFileMissing {
            let isHeard = ClipLayering.segments(spans, clip: clip.id).contains {
                $0.kind != .hidden && $0.start < end && $0.end > start
            }
            if isHeard {
                throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: clip.fileURL.path])
            }
        }

        let plan = TrackPlaybackPlan.make(for: take)
        let fileURL: URL
        let sourceStartTime: Double
        var tempo: ClipTempo?
        if let source = plan.untouchedClip(from: start, to: end, tolerance: 0.5 / rate) {
            fileURL = source.fileURL
            sourceStartTime = source.sourceStartTime + (start - source.startTime)
            tempo = take.clips.first { $0.id == source.id }?.tempo
        } else {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            fileURL = RecordingFileName.nextURL(
                in: directory, stem: prefix + RecordingFileName.cleanTrackName(name))
            do {
                try plan.write(from: start, to: end, rate: rate, destination: fileURL)
            } catch {
                try? FileManager.default.removeItem(at: fileURL)
                throw error
            }
            sourceStartTime = 0
        }
        let clip = AudioClip(startTime: start, fileURL: fileURL)
        clip.loadMetadata()
        clip.setTrim(startTime: start, sourceStartTime: sourceStartTime, duration: end - start)
        clip.sourceTakeNumber = take.takeNumber
        clip.tempo = tempo
        return clip
    }

    // MARK: Adding and deleting

    /// The number of the next take: after the highest one, or once 99 is
    /// taken the lowest free one. Nil when all are taken.
    static func nextTakeNumber(taken: Set<Int>) -> Int? {
        let next = (taken.max() ?? 0) + 1
        if next <= maximumTakeNumber { return next }
        return (1...maximumTakeNumber).first { !taken.contains($0) }
    }

    public func canAddTake(to track: AudioTrack) -> Bool {
        canChangeTakes && track.hasTakes && takes(of: track).count < Self.maximumTakeNumber
    }

    /// Adds an empty take and shows the takes.
    public func addTake(to track: AudioTrack) {
        guard canAddTake(to: track),
              let number = Self.nextTakeNumber(taken: Set(takes(of: track).map(\.takeNumber))) else { return }
        for track in groupLanes(of: track) {
            track.areTakesShown = true
            insertTakes([AudioTrack(takeNumber: number, of: track)], of: track)
        }
        audioEngine.syncTracks(tracks, fxChannels: fxChannels)
    }

    /// The last take stays: a track in take mode always has one.
    public func canDeleteTake(_ take: AudioTrack) -> Bool {
        guard canChangeTakes, let parent = parentTrack(ofTake: take) else { return false }
        return takes(of: parent).count > 1
    }

    /// Asks before deleting, since removing a take cannot be undone. The
    /// other takes keep their numbers.
    public func confirmDeleteTake(_ take: AudioTrack) {
        guard canDeleteTake(take), let parent = parentTrack(ofTake: take) else { return }
        let group = groupFolder(of: take)
        guard confirmDeletion(
                  name: "\(group?.name ?? parent.name) \(take.name)",
                  detail: group != nil
                      ? String(localized: "The take with this number and its clips will be removed from every track in the group. This cannot be undone.")
                      : String(localized: "The take and its clips will be removed. This cannot be undone.")
              ) else { return }
        deleteTake(take)
    }

    func deleteTake(_ take: AudioTrack) {
        guard canDeleteTake(take) else { return }
        let deleted = groupLanes(of: take)
        // Their S goes off here too.
        releaseSelection(ofHidden: deleted)
        for take in deleted {
            guard let parent = parentTrack(ofTake: take) else { continue }
            if parent.armedTake === take { parent.setArmedTake(nil) }
            if selectedTrackId == take.id { selectedTrackId = parent.id }
        }
        let ids = Set(deleted.map(\.id))
        rows.removeAll { ids.contains($0.id) }
        audioEngine.syncTracks(tracks, fxChannels: fxChannels)
    }

    func insertTakes(_ takes: [AudioTrack], of track: AudioTrack) {
        guard let index = rows.firstIndex(where: { $0.id == track.id }) else { return }
        // `rowsDidChange` puts them in number order and in the track's folder.
        rows.insert(contentsOf: takes.map { .track($0) }, at: index + 1)
    }

    // MARK: Naming

    /// The name for files made from a track's clips: "Vocal", or for a take
    /// "Vocal 01".
    func recordingName(for track: AudioTrack) -> String {
        guard let parent = parentTrack(ofTake: track) else { return track.name }
        return "\(parent.name) \(track.name)"
    }

    // MARK: Opening a project

    /// Turns the saved take's R on. A track whose saved take is not there
    /// (or was not saved, by MyDAW 5.1 or earlier) is not armed: recording
    /// never goes to a track in take mode itself.
    func restoreArmedTakes(from documents: [TrackDocument]) {
        let numbers = Dictionary(documents.map { ($0.id, $0.armedTakeNumber) }, uniquingKeysWith: { first, _ in first })
        for track in tracks where track.hasTakes {
            let number = numbers[track.id] ?? nil
            track.setArmedTake(number.flatMap { number in takes(of: track).first { $0.takeNumber == number } })
        }
    }

    /// Which of a project's tracks are takes, by index, with their numbers.
    ///
    /// MyDAW 5.1 and earlier read a take as an audio track and save it as
    /// one, but keep its `parentTrackID` and its number (`outputBus`), which
    /// no other audio track has. So an audio track with a parent is a take
    /// again. One whose track is gone stays an audio track (nil here).
    static func takeNumbers(in documents: [TrackDocument]) -> [Int: Int] {
        func isTake(_ document: TrackDocument) -> Bool {
            document.kind == .take || (document.kind == .audio && document.parentTrackID != nil)
        }
        let parents = Set(documents.filter { $0.kind == .audio && !isTake($0) }.map(\.id))
        let takes = documents.indices.filter { index in
            isTake(documents[index]) && documents[index].parentTrackID.map(parents.contains) == true
        }
        var taken: [UUID: Set<Int>] = [:]
        var numbers: [Int: Int] = [:]
        var unnumbered: [Int] = []
        for index in takes {
            guard let parent = documents[index].parentTrackID else { continue }
            let number = documents[index].outputBus
            if (1...maximumTakeNumber).contains(number), taken[parent, default: []].insert(number).inserted {
                numbers[index] = number
            } else {
                unnumbered.append(index)
            }
        }
        // Missing or repeated numbers (an edited file) get free ones.
        for index in unnumbered {
            guard let parent = documents[index].parentTrackID,
                  let number = nextTakeNumber(taken: taken[parent, default: []]) else { continue }
            taken[parent, default: []].insert(number)
            numbers[index] = number
        }
        return numbers
    }
}
