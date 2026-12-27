import AppKit
import Foundation

/// Analysis, view and MIDI file export (docs/AI_CONTROL_PLAN_en.md §5.6,
/// §5.13, §5.14).
@MainActor
enum AnalyzeViewCommands {
    static var all: [ControlCommand] {
        analyzeCommands + viewCommands + [exportSMF]
    }

    // MARK: analyze.*

    static var analyzeCommands: [ControlCommand] {
        [
            ControlCommand(
                "analyze.file",
                "Measures an audio file (e.g. one written by export.mix): length, sample peak (dBFS), RMS, integrated loudness (LUFS), short-term maximum, loudness range, silences. Optional start / length in seconds.",
                properties: [
                    "path": ControlSchema.string("Absolute path of the audio file."),
                    "start_sec": ControlSchema.number("Start in the file (seconds)."),
                    "length_sec": ControlSchema.number("Length to measure (seconds)."),
                ],
                required: ["path"],
                attributes: [.longRunning]
            ) { context in
                let path = (try context.params.requiredString("path") as NSString).expandingTildeInPath
                guard FileManager.default.fileExists(atPath: path) else {
                    throw ControlError(.notFound, "No file at \(path).", field: "path")
                }
                do {
                    let result = try await AudioAnalysis.analyze(
                        url: URL(fileURLWithPath: path),
                        start: try context.params.double("start_sec") ?? 0,
                        duration: try context.params.double("length_sec")
                    )
                    var json = result.json
                    json["path"] = path
                    return json
                } catch let error as ControlError {
                    throw error
                } catch {
                    throw ControlError(.invalidParams, error.localizedDescription, field: "path")
                }
            },
            ControlCommand(
                "analyze.clip",
                "Measures the audio an audio clip plays (its part of the file, before clip gain and fades): peak, RMS, loudness, silences (positions in seconds from the clip's start).",
                properties: ["clip": ClipCommands.clipSchema, "track": ControlSchema.track, "take": ClipCommands.takeSchema],
                required: ["clip"],
                attributes: [.needsProject, .longRunning]
            ) { context in
                let (track, clip) = try ClipCommands.clip(context.params, in: context.state)
                guard !clip.isFileMissing else { throw ControlError(.notFound, "The clip's file is missing.") }
                do {
                    let result = try await AudioAnalysis.analyze(url: clip.fileURL, start: clip.sourceStartTime, duration: clip.duration)
                    var json = result.json
                    json["silences"] = result.silences.prefix(50).map {
                        ["startSec": (($0.start - clip.sourceStartTime) * 100).rounded() / 100,
                         "endSec": (($0.end - clip.sourceStartTime) * 100).rounded() / 100]
                    }
                    json["clip"] = ClipCommands.clipJSON(clip, on: track, in: context.state)
                    json["clipGainDB"] = clip.gainDB
                    return json
                } catch {
                    throw ControlError(.invalidParams, error.localizedDescription)
                }
            },
        ]
    }

    // MARK: view.*

    static var viewCommands: [ControlCommand] {
        [
            ControlCommand(
                "view.open_piano_roll",
                "Opens a MIDI clip in the piano roll (the bottom panel), as a double-click does.",
                properties: ["clip": MIDICommands.clipSchema, "track": ControlSchema.track],
                required: ["clip"],
                attributes: [.needsProject]
            ) { context in
                let (track, clip) = try MIDICommands.midiClip(context.params, in: context.state)
                context.state.openPianoRoll(trackId: track.id, clipId: clip.id)
                return ["opened": MIDICommands.clipJSON(clip, on: track, in: context.state)]
            },
            ControlCommand(
                "view.show_panel",
                "Shows the mixer or the piano roll in the bottom panel.",
                properties: ["panel": ControlSchema.string("mixer or piano_roll.", enum: ["mixer", "piano_roll"])],
                required: ["panel"],
                attributes: [.needsProject]
            ) { context in
                switch try context.params.requiredString("panel") {
                case "mixer": context.state.bottomPanel = .mixer
                case "piano_roll":
                    guard context.state.pianoRoll.clip != nil else {
                        throw ControlError(.invalidParams, "No clip is open in the piano roll.", hint: "Use view.open_piano_roll.")
                    }
                    context.state.bottomPanel = .pianoRoll
                default: throw ControlError.invalid("panel", "mixer or piano_roll")
                }
                return ["panel": context.state.bottomPanel.rawValue]
            },
            ControlCommand(
                "view.zoom",
                "Sets the arranger's horizontal zoom in pixels per second.",
                properties: ["pixels_per_second": ControlSchema.number("Zoom (pixels per second).")],
                required: ["pixels_per_second"],
                attributes: [.needsProject]
            ) { context in
                guard let value = try context.params.double("pixels_per_second"), value > 0 else {
                    throw ControlError.invalid("pixels_per_second", "a positive number")
                }
                let clamped = min(ProjectState.maximumPixelsPerSecond, max(ProjectState.minimumPixelsPerSecond, CGFloat(value)))
                context.state.setPixelsPerSecond(clamped)
                return ["pixelsPerSecond": Double(context.state.pixelsPerSecond)]
            },
            ControlCommand(
                "view.screenshot",
                "Saves a PNG of MyDAW's main window (as MyDAW draws it) so the AI can look at the screen. Returns the file path.",
                properties: ["path": ControlSchema.string("Where to save (default: a temporary file).")],
                attributes: []
            ) { context in
                guard let window = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.styleMask.contains(.titled) && $0.title.contains("MyDAW") })
                        ?? NSApp.mainWindow,
                      let view = window.contentView,
                      let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
                    throw ControlError(.notFound, "MyDAW's window is not on screen.")
                }
                view.cacheDisplay(in: view.bounds, to: bitmap)
                guard let data = bitmap.representation(using: .png, properties: [:]) else {
                    throw ControlError(.internalError, "Could not make the image.")
                }
                let url = try context.params.string("path").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
                    ?? FileManager.default.temporaryDirectory.appendingPathComponent("MyDAW-screen-\(Int(Date().timeIntervalSince1970)).png")
                do {
                    try data.write(to: url, options: .atomic)
                } catch {
                    throw ControlError(.invalidParams, "Could not write \(url.path): \(error.localizedDescription)", field: "path")
                }
                return ["path": url.path, "width": bitmap.pixelsWide, "height": bitmap.pixelsHigh]
            },
        ]
    }

    // MARK: midiclip.export_smf

    static var exportSMF: ControlCommand {
        ControlCommand(
            "midiclip.export_smf",
            "Writes a MIDI clip (what it plays: notes and controller events inside the clip) to a Standard MIDI File (format 0, the project's tempo and time signature). By default the file starts at the clip's start; with keep_position it starts at the song's start.",
            properties: [
                "clip": MIDICommands.clipSchema, "track": ControlSchema.track,
                "path": ControlSchema.string("Output .mid file (absolute)."),
                "keep_position": ControlSchema.boolean("Keep the clip's place on the timeline."),
                "overwrite": ControlSchema.boolean("Replace an existing file."),
            ],
            required: ["clip", "path"],
            attributes: [.needsProject]
        ) { context in
            let state = context.state
            let (track, clip) = try MIDICommands.midiClip(context.params, in: state)
            var url = URL(fileURLWithPath: (try context.params.requiredString("path") as NSString).expandingTildeInPath)
            if url.pathExtension.lowercased() != "mid" && url.pathExtension.lowercased() != "midi" {
                url.appendPathExtension("mid")
            }
            if FileManager.default.fileExists(atPath: url.path), try context.params.bool("overwrite") != true {
                throw ControlError(.needsConfirmation, "\(url.lastPathComponent) already exists.", field: "path",
                                   hint: "Ask the user, then send again with overwrite: true.")
            }
            let offset = try context.params.bool("keep_position") == true ? clip.startTick : 0
            let data = smfData(clip: clip, name: track.name, offset: offset,
                               bpm: state.audioEngine.bpm, meter: state.audioEngine.meter)
            do {
                try data.write(to: url, options: .atomic)
            } catch {
                throw ControlError(.invalidParams, "Could not write \(url.path): \(error.localizedDescription)", field: "path")
            }
            return ["path": url.path, "notes": clip.audibleNotes.count, "bytes": data.count]
        }
    }

    private static func variableLength(_ value: Int) -> [UInt8] {
        var value = max(0, value)
        var bytes = [UInt8(value & 0x7F)]
        value >>= 7
        while value > 0 {
            bytes.insert(UInt8(value & 0x7F) | 0x80, at: 0)
            value >>= 7
        }
        return bytes
    }

    static func smfData(clip: MIDIClip, name: String, offset: Int, bpm: Double, meter: MusicalMeter) -> Data {
        // (tick, order, bytes): at one tick, note-offs before the rest.
        var events: [(Int, Int, [UInt8])] = []
        let visible = clip.contentOffsetTicks..<(clip.contentOffsetTicks + clip.lengthTicks)
        let toFile = { (contentTick: Int) in clip.timelineTick(ofContentTick: contentTick) - clip.startTick + offset }
        for note in clip.notes where visible.contains(note.startTick) && !note.isMuted {
            let on = toFile(note.startTick)
            let off = min(toFile(note.endTick), toFile(visible.upperBound))
            events.append((on, 1, [0x90 | note.channel, note.pitch, note.velocity]))
            events.append((max(on + 1, off), 0, [0x80 | note.channel, note.pitch, 0x40]))
        }
        for event in clip.events where visible.contains(event.tick) {
            let bytes = [event.status, event.data1, event.data2]
            events.append((toFile(event.tick), 2, Array(bytes.prefix(event.byteCount))))
        }
        events.sort { ($0.0, $0.1) < ($1.0, $1.1) }

        var track: [UInt8] = []
        let title = Array(name.utf8.prefix(120))
        track += [0x00, 0xFF, 0x03] + variableLength(title.count) + title
        let tempo = Int((60_000_000.0 / max(20, min(400, bpm))).rounded())
        track += [0x00, 0xFF, 0x51, 0x03, UInt8((tempo >> 16) & 0xFF), UInt8((tempo >> 8) & 0xFF), UInt8(tempo & 0xFF)]
        let denominatorPower = UInt8(meter.beatUnit == 8 ? 3 : 2)
        track += [0x00, 0xFF, 0x58, 0x04, UInt8(meter.beatsPerBar), denominatorPower, 24, 8]
        var last = 0
        for (tick, _, bytes) in events {
            track += variableLength(tick - last) + bytes
            last = tick
        }
        track += [0x00, 0xFF, 0x2F, 0x00]

        var data = Data("MThd".utf8)
        data += [0, 0, 0, 6, 0, 0, 0, 1]
        let division = MIDITiming.ticksPerBeat
        data += [UInt8(division >> 8), UInt8(division & 0xFF)]
        data += Data("MTrk".utf8)
        let length = track.count
        data += [UInt8((length >> 24) & 0xFF), UInt8((length >> 16) & 0xFF), UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF)]
        data += track
        return data
    }
}
