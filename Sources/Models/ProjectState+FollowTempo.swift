import AppKit
import Foundation

/// Audio clips that follow the tempo: which stretched copy each of them
/// needs, and making it (see `ClipTempo`, `ClipStretcher`).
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
        var tempo: ClipTempo
        let original: URL
        let duration: Double
        let offset: Double
        let warp: ClipWarp
        /// Ticks in the recording of the clip's edges and its fades' ends.
        let start: Double, end: Double, fadeInEnd: Double, fadeOutStart: Double
        var together: [URL]
    }

    /// Gives every following clip the copy for the song's tempo where it now
    /// is. Its start stays where it is; its end and fades keep their place in
    /// the recording. Throws without changing a clip.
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
                guard let tempo = clip.tempo, tempo.follows || tempo.rendered != nil, clip.originalDuration > 0,
                      exists(clip.recordingURL) else { return nil }
                return (track: track, clip: clip)
            }
        }
        guard !targets.isEmpty else { return }

        var plans: [StretchPlan] = []
        let ids = Set(targets.map(\.clip.id))
        for set in groupedClips(targets) {
            var members = set.filter { ids.contains($0.clip.id) }.map { plan(for: $0.clip, at: map) }
            // Recorded together: stretched together.
            if members.count > 1, let first = members.first, members.allSatisfy({ isAlongside($0, first) }) {
                let all = Array(Set(members.map(\.original))).sorted { $0.lastPathComponent < $1.lastPathComponent }
                for index in members.indices { members[index].together = all }
            }
            plans += members
        }

        var changes: [(plan: StretchPlan, url: URL)] = []
        var jobs: [String: StretchJob] = [:]
        for plan in plans {
            // Most clips of an edit: still the same copy.
            if plan.tempo.follows, let rendered = plan.tempo.rendered, rendered.tempos == map.tempos,
               abs(rendered.offset - plan.offset) < 0.001, rendered.together == plan.together, exists(plan.clip.fileURL) { continue }
            let stretches = plan.tempo.follows && !plan.warp.isUnchanged(duration: plan.duration)
            guard stretches else {
                if plan.tempo.rendered != nil { changes.append((plan, plan.original)) }
                continue
            }
            func url(_ original: URL) -> URL {
                stretchedFolder.appendingPathComponent(plan.warp.fileName(original: original, together: plan.together, duration: plan.duration))
            }
            let destination = url(plan.original)
            changes.append((plan, destination))
            if !exists(destination) {
                let job = StretchJob(originals: plan.together, destinations: plan.together.map(url), warp: plan.warp, duration: plan.duration)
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

        for (plan, url) in changes {
            var tempo = plan.tempo
            tempo.rendered = url == plan.original ? nil : ClipTempo.Rendered(
                original: plan.original, together: plan.together, duration: plan.duration, tempos: map.tempos, offset: plan.offset)
            guard url != plan.clip.fileURL else {
                // Moved, but still the same copy.
                if tempo != plan.clip.tempo { plan.clip.tempo = tempo }
                continue
            }
            let time = { (tick: Double) in
                tempo.rendered == nil
                    ? TempoMap(tempos: tempo.tempos, meters: []).seconds(atTick: tick) - tempo.origin
                    : plan.warp.heardTime(atTick: tick)
            }
            let start = max(0, time(plan.start)), end = time(plan.end)
            plan.clip.play(url, tempo: tempo, sourceStartTime: start, duration: end - start,
                           fadeIn: time(plan.fadeInEnd) - start, fadeOut: end - time(plan.fadeOutStart))
        }
    }

    private func plan(for clip: AudioClip, at map: TempoMap) -> StretchPlan {
        let tempo = clip.tempo ?? recordedTempo(of: clip, at: map)
        let original = tempo.rendered?.original ?? clip.fileURL
        let edge = clip.sourceStartTime
        let start = tempo.contentTick(atFileTime: edge)
        let offset = map.ticks(atSeconds: clip.startTime) - start
        return StretchPlan(
            clip: clip, tempo: tempo, original: original,
            duration: tempo.rendered?.duration ?? clip.originalDuration,
            offset: offset,
            warp: ClipWarp(tempo: tempo, tempos: map.tempos, offset: offset),
            start: start,
            end: tempo.contentTick(atFileTime: edge + clip.duration),
            fadeInEnd: tempo.contentTick(atFileTime: edge + clip.fadeInDuration),
            fadeOutStart: tempo.contentTick(atFileTime: edge + clip.duration - clip.fadeOutDuration),
            together: [original])
    }

    private func isAlongside(_ a: StretchPlan, _ b: StretchPlan) -> Bool {
        a.tempo.follows == b.tempo.follows && a.tempo.tempos == b.tempo.tempos
            && abs(a.tempo.origin - b.tempo.origin) < 1e-6 && abs(a.offset - b.offset) < 0.01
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
                    : folder.appendingPathComponent(warp.fileName(original: $0, together: rendered.together, duration: rendered.duration))
            }
            jobs[destinations.map(\.path).joined(separator: "/")] = StretchJob(
                originals: rendered.together, destinations: destinations, warp: warp, duration: rendered.duration)
        }
        do {
            try ClipStretcher.run(jobs.sorted { $0.key < $1.key }.map(\.value))
        } catch {
            print("Could not make stretched recordings again: \(error)")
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
