import AppKit
import Foundation

/// Audio clips that follow the tempo or have their pitch changed: which
/// converted copy each of them needs, and making it (see `ClipTempo`, `ClipStretcher`).
extension ProjectState {
    var stretchedFolder: URL {
        audioEngine.recordingsDirectory.standardizedFileURL.appendingPathComponent("Stretched", isDirectory: true)
    }

    // MARK: Turning it on and off

    /// Turns following on for the clips, and the ones that go with them in a
    /// group; off when all of them follow. One undo step.
    public func toggleFollowTempo(trackId: UUID, clipId: UUID) {
        selectForMenu(trackId: trackId, clipId: clipId)
        let targets = menuTargets(trackId: trackId, clipId: clipId).filter { !$0.clip.isFileMissing }
        setFollowTempo(targets.contains { !$0.clip.followsTempo }, targets)
    }

    func setFollowTempo(_ follows: Bool, _ targets: [(track: AudioTrack, clip: AudioClip)]) {
        guard canEditTempoMap, !targets.isEmpty else { return }
        beginClipEdit()
        for member in groupedClips(targets).flatMap({ $0 }) {
            var tempo = member.clip.tempo ?? recordedTempo(of: member.clip, at: tempoMap)
            tempo.follows = follows
            member.clip.tempo = tempo
        }
        endClipEdit()
        audioEngine.syncTracks(tracks, fxChannels: fxChannels)
    }

    /// Changes the clips' pitch to `value`; nil: back to the recording's.
    /// Those that go together in a group get the value of the first of them.
    /// One undo step.
    func setPitch(of targets: [(track: AudioTrack, clip: AudioClip)], to value: (AudioClip) -> ClipPitch?) {
        let targets = targets.filter { !$0.clip.isFileMissing }
        guard canChangeClipPitch, !targets.isEmpty else { return }
        beginClipEdit()
        for set in groupedClips(targets) {
            let pitch = value(set[0].clip)
            for member in set where member.clip.tempo?.pitch != pitch {
                var tempo = member.clip.tempo ?? recordedTempo(of: member.clip, at: tempoMap)
                tempo.pitch = pitch
                member.clip.tempo = tempo
            }
        }
        endClipEdit()
        audioEngine.syncAfterClipEdit(tracks, fxChannels: fxChannels)
    }

    /// A clip that has seen no tempo change yet was recorded at the song's
    /// tempos, where it is.
    func recordedTempo(of clip: AudioClip, at map: TempoMap) -> ClipTempo {
        ClipTempo(tempos: map.tempos, origin: clip.startTime - clip.sourceStartTime)
    }

    /// In a song whose tempo changes, a clip's place says what tempo it was
    /// recorded at: noted before an edit can move it.
    func noteRecordedTempos() {
        let map = tempoMap
        guard !map.hasOneTempo, !audioEngine.isRecording, !audioEngine.isRecordingLocked else { return }
        for clip in tracks.flatMap(\.clips) where clip.tempo == nil {
            clip.tempo = recordedTempo(of: clip, at: map)
        }
    }

    // MARK: Keeping the copies right

    private struct StretchPlan {
        let clip: AudioClip
        let tempo: ClipTempo
        let original: URL
        /// Length of the recording in seconds.
        let duration: Double
        /// Ticks from the recording's own tempos to where the clip now is.
        let place: Double
        /// Whether the clip plays a copy, and the curve of that one: the
        /// recording's own tempos when only the pitch is changed.
        let needsCopy: Bool
        let tempos: [TempoPoint]
        let offset: Double
        /// Ticks in the recording of the clip's edges and its fades' ends.
        let start: Double, end: Double, fadeInEnd: Double, fadeOutStart: Double
        var together: [URL]
        /// What a copy with another pitch covers; nil: all of the recording.
        var part: RecordingPart?

        var warp: ClipWarp { ClipWarp(tempo: tempo, tempos: tempos, offset: offset, start: part?.start ?? 0) }

        /// The clip's edges in the recording, in seconds.
        var used: RecordingPart {
            let recorded = TempoMap(tempos: tempo.tempos, meters: [])
            return RecordingPart(start: recorded.seconds(atTick: start) - tempo.origin, end: recorded.seconds(atTick: end) - tempo.origin)
        }

        /// The part its present copy covers, while the clip's edges are not
        /// too near its ends.
        var presentPart: RecordingPart? {
            guard let rendered = tempo.rendered, rendered.pitch == tempo.pitch, let start = rendered.start else { return nil }
            let part = RecordingPart(start: start, end: start + rendered.duration)
            let used = used
            guard part.start <= 0 || part.start <= used.start - RecordingPart.leastSpare,
                  part.end >= duration - 0.001 || part.end >= used.end + RecordingPart.leastSpare else { return nil }
            return part
        }

        private var changesOnlyPitch: Bool { tempos == tempo.tempos && offset == 0 }

        /// Whether one copy can serve both.
        func sharesCopy(with other: StretchPlan) -> Bool {
            guard together == other.together, tempo.pitch == other.tempo.pitch else { return false }
            // Without stretching it does not matter where they were recorded.
            return changesOnlyPitch && other.changesOnlyPitch
                || tempo.tempos == other.tempo.tempos && abs(tempo.origin - other.tempo.origin) < 1e-6
                    && tempos == other.tempos && abs(offset - other.offset) < 0.01
        }
    }

    /// A part of a recording, in seconds.
    private struct RecordingPart: Equatable {
        /// Converted on each side of what a clip uses, so its edges can be
        /// drawn out; made again when less than `leastSpare` is left.
        static let spare = 5.0
        static let leastSpare = 1.0

        var start: Double
        var end: Double

        func union(_ other: RecordingPart) -> RecordingPart {
            RecordingPart(start: min(start, other.start), end: max(end, other.end))
        }

        /// With the spare sides, in whole seconds within the recording.
        func widened(within duration: Double) -> RecordingPart {
            let first = max(0, (start - Self.spare).rounded(.down))
            let last = min(duration, (end + Self.spare).rounded(.up))
            // A clip beyond the end of its recording plays silence.
            return first < last ? RecordingPart(start: first, end: last) : RecordingPart(start: 0, end: duration)
        }
    }

    /// Gives every following clip the copy for the song's tempo where it now
    /// is, and every clip with a changed pitch one with that pitch. Its start
    /// stays where it is; its end and fades keep their place in the
    /// recording. Throws without changing a clip.
    func refreshStretchedClips() throws {
        let map = tempoMap
        var known: [URL: Bool] = [:]
        func exists(_ url: URL) -> Bool {
            if let answer = known[url] { return answer }
            let answer = FileManager.default.fileExists(atPath: url.path)
            known[url] = answer
            return answer
        }
        let targets = tracks.flatMap { track in
            track.clips.compactMap { clip -> (track: AudioTrack, clip: AudioClip)? in
                // Without a noted tempo the song's has not changed since. A
                // recording that is gone must not stand in the way of the rest.
                guard let tempo = clip.tempo, tempo.follows || tempo.rendered != nil || tempo.pitch != nil, clip.originalDuration > 0,
                      exists(clip.recordingURL) else { return nil }
                return (track: track, clip: clip)
            }
        }
        guard !targets.isEmpty else { return }

        var plans: [StretchPlan] = []
        var lengths: [URL: Double] = [:]
        /// Plans whose copy needs a new part of the recording, by index.
        var newParts: [(members: [Int], part: RecordingPart)] = []
        let ids = Set(targets.map(\.clip.id))
        for set in groupedClips(targets) {
            var members = set.filter { ids.contains($0.clip.id) }.map { plan(for: $0.clip, at: map, lengths: &lengths) }
            // Recorded together: converted together.
            let isTogether = members.count > 1 && members.allSatisfy { isAlongside($0, members[0]) }
            if isTogether {
                let all = Array(Set(members.map(\.original))).sorted { $0.lastPathComponent < $1.lastPathComponent }
                for index in members.indices { members[index].together = all }
            }
            let first = plans.count
            plans += members
            let indices = Array(first..<plans.count)
            for shared in isTogether ? [indices] : indices.map({ [$0] }) {
                guard let lead = shared.first.map({ plans[$0] }), lead.needsCopy, lead.tempo.pitch != nil else { continue }
                if let part = lead.presentPart, shared.allSatisfy({ plans[$0].presentPart == part }) {
                    for index in shared { plans[index].part = part }
                    continue
                }
                // Clips near one another in a recording share a copy, so the
                // sound goes on without a break where they meet.
                var entry = (members: shared, part: shared.dropFirst().reduce(lead.used) { $0.union(plans[$1].used) }.widened(within: lead.duration))
                newParts.removeAll { other in
                    guard plans[other.members[0]].sharesCopy(with: lead),
                          other.part.start < entry.part.end, entry.part.start < other.part.end else { return false }
                    entry = (entry.members + other.members, entry.part.union(other.part))
                    return true
                }
                newParts.append(entry)
            }
        }
        for entry in newParts {
            for index in entry.members { plans[index].part = entry.part }
        }

        var changes: [(plan: StretchPlan, warp: ClipWarp, url: URL)] = []
        var jobs: [String: StretchJob] = [:]
        for plan in plans {
            guard plan.needsCopy else {
                if plan.tempo.rendered != nil { changes.append((plan, plan.warp, plan.original)) }
                continue
            }
            let duration = plan.part.map { $0.end - $0.start } ?? plan.duration
            // Most clips of an edit: still the same copy.
            if let rendered = plan.tempo.rendered, rendered.tempos == plan.tempos,
               abs(rendered.offset - plan.offset) < 0.001, rendered.together == plan.together,
               rendered.pitch == plan.tempo.pitch, rendered.start == plan.part?.start, abs(rendered.duration - duration) < 1e-6,
               exists(plan.clip.fileURL) { continue }
            let warp = plan.warp
            func url(_ original: URL) -> URL {
                stretchedFolder.appendingPathComponent(warp.fileName(
                    original: original, together: plan.together, start: plan.part?.start, duration: duration, pitch: plan.tempo.pitch))
            }
            let destination = url(plan.original)
            changes.append((plan, warp, destination))
            if !exists(destination) {
                let job = StretchJob(
                    originals: plan.together, destinations: plan.together.map(url), warp: warp,
                    start: plan.part?.start ?? 0, duration: duration, pitch: plan.tempo.pitch)
                jobs[job.destinations.map(\.path).joined(separator: "/")] = job
            }
        }
        try ClipStretcher.run(jobs.sorted { $0.key < $1.key }.map(\.value))
        // Nothing should change the clips during the wait; if something did,
        // the whole edit is taken back rather than half of it kept.
        if !jobs.isEmpty {
            let present = Set(tracks.flatMap(\.clips).map(ObjectIdentifier.init))
            guard plans.allSatisfy({ present.contains(ObjectIdentifier($0.clip)) }) else { throw CancellationError() }
        }

        for (plan, warp, url) in changes {
            var tempo = plan.tempo
            tempo.rendered = url == plan.original ? nil : ClipTempo.Rendered(
                original: plan.original, together: plan.together, start: plan.part?.start,
                duration: plan.part.map { $0.end - $0.start } ?? plan.duration,
                pitch: tempo.pitch, tempos: plan.tempos, offset: plan.offset)
            guard url != plan.clip.fileURL else {
                // Moved, but still the same copy.
                if tempo != plan.clip.tempo { plan.clip.tempo = tempo }
                continue
            }
            let time = { (tick: Double) in
                tempo.rendered == nil
                    ? TempoMap(tempos: tempo.tempos, meters: []).seconds(atTick: tick) - tempo.origin
                    : warp.heardTime(atTick: tick)
            }
            let start = max(0, time(plan.start)), end = time(plan.end)
            plan.clip.play(url, tempo: tempo, sourceStartTime: start, duration: end - start,
                           fadeIn: time(plan.fadeInEnd) - start, fadeOut: end - time(plan.fadeOutStart))
        }
    }

    /// `lengths`: of recordings looked up so far.
    private func plan(for clip: AudioClip, at map: TempoMap, lengths: inout [URL: Double]) -> StretchPlan {
        let tempo = clip.tempo ?? recordedTempo(of: clip, at: map)
        let rendered = tempo.rendered
        let original = rendered?.original ?? clip.fileURL
        var duration = rendered?.duration ?? clip.originalDuration
        if let start = rendered?.start {
            // The copy knows only its own part.
            duration = lengths[original]
                ?? (try? ClipAudioProcessing.fileInfo(original)).map { Double($0.length) / $0.sampleRate }
                ?? start + duration
            lengths[original] = duration
        }
        let edge = clip.sourceStartTime
        let start = tempo.contentTick(atFileTime: edge)
        let place = map.ticks(atSeconds: clip.startTime) - start
        // Quicker than looking along the curve again.
        let isStretchedForNow = rendered.map { tempo.isStretched && $0.tempos == map.tempos && abs($0.offset - place) < 0.001 } ?? false
        let stretches = tempo.follows
            && (isStretchedForNow || !ClipWarp(tempo: tempo, tempos: map.tempos, offset: place).isUnchanged(duration: duration))
        return StretchPlan(
            clip: clip, tempo: tempo, original: original, duration: duration, place: place,
            needsCopy: stretches || tempo.pitch != nil,
            tempos: stretches ? map.tempos : tempo.tempos,
            offset: stretches ? place : 0,
            start: start,
            end: tempo.contentTick(atFileTime: edge + clip.duration),
            fadeInEnd: tempo.contentTick(atFileTime: edge + clip.fadeInDuration),
            fadeOutStart: tempo.contentTick(atFileTime: edge + clip.duration - clip.fadeOutDuration),
            together: [original])
    }

    private func isAlongside(_ a: StretchPlan, _ b: StretchPlan) -> Bool {
        a.tempo.follows == b.tempo.follows && a.tempo.pitch == b.tempo.pitch && a.tempo.tempos == b.tempo.tempos
            && abs(a.tempo.origin - b.tempo.origin) < 1e-6 && abs(a.place - b.place) < 0.01
            && abs(a.duration - b.duration) < 1e-6 && a.clip.sampleRate == b.clip.sampleRate
    }

    /// Makes copies that are gone again (a deleted Stretched folder), as
    /// they were. What cannot be made stays missing.
    static func restoreMissingStretchedFiles(_ clips: [(file: URL, tempo: ClipTempo?)]) {
        var jobs: [String: StretchJob] = [:]
        for clip in clips {
            guard let tempo = clip.tempo, let rendered = tempo.rendered, let warp = tempo.warp,
                  !FileManager.default.fileExists(atPath: clip.file.path),
                  rendered.together.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else { continue }
            let folder = clip.file.deletingLastPathComponent()
            let destinations = rendered.together.map {
                $0 == rendered.original
                    ? clip.file
                    : folder.appendingPathComponent(warp.fileName(
                        original: $0, together: rendered.together, start: rendered.start, duration: rendered.duration, pitch: rendered.pitch))
            }
            jobs[destinations.map(\.path).joined(separator: "/")] = StretchJob(
                originals: rendered.together, destinations: destinations, warp: warp,
                start: rendered.start ?? 0, duration: rendered.duration, pitch: rendered.pitch)
        }
        do {
            try ClipStretcher.run(jobs.sorted { $0.key < $1.key }.map(\.value))
        } catch {
            print("Could not make converted recordings again: \(error)")
        }
    }

    /// Deletes stretched copies no project here plays: they are made again
    /// when needed.
    func deleteUnusedStretchedFiles(keeping others: [URL]) {
        let key = { (url: URL) in url.standardizedFileURL.path.precomposedStringWithCanonicalMapping }
        let used = Set((tracks.flatMap { $0.clips.map(\.fileURL) } + others).map(key))
        let files = (try? FileManager.default.contentsOfDirectory(at: stretchedFolder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        for file in files where file.pathExtension.lowercased() == "wav" && !used.contains(key(file)) {
            // Only what this folder's names look like: recording, "_", ten hex digits.
            let name = file.deletingPathExtension().lastPathComponent
            guard name.range(of: "_[0-9a-f]{10}$", options: .regularExpression) != nil else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }
}
