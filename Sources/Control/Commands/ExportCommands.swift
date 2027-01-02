import Foundation

/// Export, recording and audio settings (docs/AI_CONTROL_PLAN_en.md §5.11,
/// §5.12). The export runs in the background: export.mix
/// starts it and export.status follows it.
@MainActor
enum ExportCommands {
    struct Job {
        var path: String
        var stage = "capturing"
        var progress = 0.0
        var done = false
        var error: String?
        var started = Date()
        var durationSec: Double
    }

    private static var job: Job?
    private static var task: Task<Void, Never>?

    /// As `export.cancel`, from MyDAW's window.
    static func cancelJob() {
        guard job?.done == false else { return }
        job?.stage = "cancelling"
        task?.cancel()
    }

    static func jobJSON() -> [String: Any] {
        guard let job else { return ["exporting": false] }
        var entry: [String: Any] = [
            "exporting": !job.done,
            "path": job.path,
            "stage": job.stage,
            "progress": (job.progress * 1000).rounded() / 1000,
            "done": job.done,
            "mixLengthSec": job.durationSec,
            "elapsedSec": (Date().timeIntervalSince(job.started) * 10).rounded() / 10,
        ]
        if let error = job.error { entry["error"] = error }
        return entry
    }

    static var all: [ControlCommand] {
        [
            ControlCommand(
                "export.mix",
                "Exports the master mix to a file in the background, offline (silently and usually much faster than the range plays; real_time: true renders it as it plays, for plug-ins that cannot work offline): it returns at once; follow it with export.status. Range default: punch range if on, else the song flags, else to the end of the last clip. Format wav (16/24-bit) or mp3 (128-320 kbps, 44.1/48 kHz). An existing file needs overwrite: true.",
                properties: [
                    "path": ControlSchema.string("Output file (absolute; .wav or .mp3). Default: <project folder>/<project>_Master_Mix.<ext>."),
                    "start": ControlSchema.position,
                    "end": ControlSchema.position,
                    "format": ControlSchema.string("wav (default) or mp3.", enum: ["wav", "mp3"]),
                    "sample_rate": ControlSchema.number("44100, 48000 or 96000 (wav). Default: the project's."),
                    "bit_depth": ControlSchema.integer("16 or 24 (wav, default 24)."),
                    "mp3_bitrate": ControlSchema.integer("128, 192, 256 or 320 (default 320)."),
                    "real_time": ControlSchema.boolean("Render in real time instead of offline (default false)."),
                    "overwrite": ControlSchema.boolean("Replace an existing file."),
                ],
                attributes: [.needsProject, .stoppedOnly, .longRunning, .core]
            ) { context in
                let state = context.state
                let params = context.params
                if state.isExportingMasterMix { throw ControlError(.busy, "An export is running.", hint: "Follow it with export.status.") }
                var settings = state.masterExportSettings
                let format = try params.string("format") ?? (try params.string("path")).map { ($0 as NSString).pathExtension.lowercased() }.flatMap { $0 == "mp3" ? "mp3" : nil } ?? "wav"
                guard let fileFormat = ExportSettings.FileFormat(rawValue: format) else { throw ControlError.invalid("format", "wav or mp3") }
                if fileFormat == .mp3 && !ExportEncoder.isMP3Available {
                    throw ControlError(.invalidParams, "MP3 export is not available on this Mac.", field: "format")
                }
                settings.format = fileFormat
                settings.sampleRate = try params.double("sample_rate") ?? state.audioEngine.hardwareSampleRate
                let rates = fileFormat == .mp3 ? ExportSettings.mp3SampleRates : ExportSettings.sampleRates
                guard rates.contains(settings.sampleRate) else {
                    throw ControlError.invalid("sample_rate", rates.map { String(Int($0)) }.joined(separator: ", "))
                }
                if let depth = try params.int("bit_depth") {
                    guard ExportSettings.wavBitDepths.contains(depth) else { throw ControlError.invalid("bit_depth", "16 or 24") }
                    settings.wavBitDepth = depth
                }
                if let bitrate = try params.int("mp3_bitrate") {
                    guard ExportSettings.mp3Bitrates.contains(bitrate) else { throw ControlError.invalid("mp3_bitrate", "128, 192, 256 or 320") }
                    settings.mp3Mode = .constant
                    settings.mp3Bitrate = bitrate
                }
                settings.rendersInRealTime = try params.bool("real_time") ?? false
                let range = state.masterExportDefaultRange
                let start = try ControlUnits.position(params, "start", in: state) ?? range.start
                let end = try ControlUnits.position(params, "end", in: state) ?? range.end
                guard end - start >= 0.1 else { throw ControlError.invalid("end", "after 'start' (the mix is empty?)") }
                guard end <= ProjectFileLimits.maximumSeconds else { throw ControlError.invalid("end", "within the project's length limit") }

                let url: URL
                if let path = try params.string("path") {
                    var expanded = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
                    if expanded.pathExtension.lowercased() != fileFormat.fileExtension {
                        expanded.appendPathExtension(fileFormat.fileExtension)
                    }
                    url = expanded
                } else {
                    let base = state.currentProjectURL?.deletingPathExtension().lastPathComponent ?? "MyDAW"
                    url = state.masterExportFolder.appendingPathComponent("\(base)_Master_Mix.\(fileFormat.fileExtension)")
                }
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path, isDirectory: &isDirectory),
                      isDirectory.boolValue else {
                    throw ControlError(.notFound, "No folder \(url.deletingLastPathComponent().path).", field: "path")
                }
                if FileManager.default.fileExists(atPath: url.path), try params.bool("overwrite") != true {
                    throw ControlError(.needsConfirmation, "\(url.lastPathComponent) already exists.", field: "path",
                                       hint: "Ask the user, then send again with overwrite: true (or another path).")
                }
                settings.normalize()
                startJob(url: url, start: start, end: end, settings: settings, state: state)
                return jobJSON()
            },
            ControlCommand(
                "export.status",
                "The running or last export: stage (loading_instruments, capturing, converting, cancelling, plugin_not_responding), progress 0…1, done, error, file.",
                attributes: [.core]
            ) { context in
                var status = jobJSON()
                if context.state.audioEngine.isRenderHung {
                    status["stage"] = "plugin_not_responding"
                    status["hint"] = CommandRegistry.hungExportHint
                }
                return status
            },
            ControlCommand(
                "export.cancel",
                "Stops the running export (the partial file is removed).",
                attributes: []
            ) { _ in
                guard task != nil, job?.done == false else { throw ControlError(.invalidParams, "No export is running.") }
                cancelJob()
                return ["cancelled": true]
            },
            ControlCommand(
                "transport.record",
                "Starts recording on the armed tracks (track.set_record_arm; take.set_record_arm for a track in take mode) from the playhead, as the Record button (punch and rollback settings apply). Stop with transport.stop.",
                attributes: [.needsProject, .stoppedOnly, .destructive],
                confirmation: { _ in "Recording starts at once and writes new takes on the armed tracks." }
            ) { context in
                let state = context.state
                let armed = state.tracks.filter { $0.isRecordArmed && $0.kind != .take }
                guard !armed.isEmpty else {
                    throw ControlError(.invalidParams, "No track is armed for recording.", hint: "Arm one with track.set_record_arm, or a take with take.set_record_arm.")
                }
                var failure: String?
                state.toggleTransport(recordArmedTracks: true, onRecordingStartFailed: { failure = $0 })
                _ = await ControlCommands.wait(timeout: 3) { failure != nil || state.audioEngine.isRecording || state.audioEngine.isRecordPass }
                // One that comes later is shown to the user.
                state.recordingStartFailureHandler = nil
                if let failure { throw ControlError(.internalError, failure) }
                var result = StateSerializer.transport(state)
                result["armed"] = armed.map(\.name)
                return result
            },
            ControlCommand(
                "audio.get_devices",
                "Audio devices: the input and output devices on this Mac and the ones in use, sample rate, buffer size, input channels. (Changing them is done by the user in MyDAW's settings.)",
                attributes: []
            ) { context in
                let devices = context.state.deviceManager
                let name = { (id: UInt32, list: [AudioDeviceOption]) in list.first { $0.id == id }?.name ?? "" }
                return [
                    "input": name(devices.selectedInputDeviceID, devices.inputDevices),
                    "output": name(devices.selectedOutputDeviceID, devices.outputDevices),
                    "inputs": devices.inputDevices.map(\.name),
                    "outputs": devices.outputDevices.map(\.name),
                    "sampleRate": context.state.audioEngine.hardwareSampleRate,
                    "bufferFrames": devices.bufferFrameSize,
                    "inputChannels": devices.hardwareInputChannelCount,
                ]
            },
        ]
    }

    private static func startJob(url: URL, start: Double, end: Double, settings: ExportSettings, state: ProjectState) {
        job = Job(path: url.path, durationSec: ((end - start) * 10).rounded() / 10)
        state.isExportingMasterMix = true
        let captureURL = FileManager.default.temporaryDirectory.appendingPathComponent("MyDAW-export-\(UUID().uuidString).caf")
        task = Task { @MainActor in
            var writing = false
            defer {
                try? FileManager.default.removeItem(at: captureURL)
                state.isExportingMasterMix = false
                task = nil
            }
            do {
                try await state.captureMasterMix(
                    to: captureURL, startTime: start, endTime: end,
                    inRealTime: settings.rendersInRealTime,
                    onStage: { job?.stage = $0 == .loadingInstruments ? "loading_instruments" : "capturing" },
                    progress: { fraction in job?.progress = fraction }
                )
                try Task.checkCancellation()
                job?.stage = "converting"
                job?.progress = 0
                writing = true
                let conversion = Task.detached(priority: .userInitiated) {
                    try ExportEncoder.encode(source: captureURL, to: url, settings: settings) { fraction in
                        Task { @MainActor in job?.progress = fraction }
                    }
                }
                try await withTaskCancellationHandler {
                    try await conversion.value
                } onCancel: {
                    conversion.cancel()
                }
                job?.progress = 1
                job?.done = true
                ControlLog.write("export finished: \(url.path)")
            } catch {
                if writing { try? FileManager.default.removeItem(at: url) }
                job?.done = true
                job?.error = (Task.isCancelled || error is CancellationError) ? "Cancelled." : error.localizedDescription
                ControlLog.write("export failed: \(job?.error ?? "")")
            }
        }
    }
}
