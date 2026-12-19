import AVFoundation
import Foundation

/// Levels of an audio file for external control (analyze.*): the AI cannot
/// listen, so it gets numbers. Loudness follows ITU-R BS.1770-4 / EBU R128
/// (K-weighting, 400 ms blocks with 75 % overlap, -70 LUFS absolute and
/// -10 LU relative gates); short-term is 3 s windows every 100 ms.
enum AudioAnalysis {
    struct Result {
        var durationSec: Double
        var sampleRate: Double
        var channels: Int
        var peakDB: Double
        var rmsDB: Double
        var integratedLUFS: Double
        var shortTermMaxLUFS: Double
        var loudnessRangeLU: Double?
        /// Runs of silence (below -60 dBFS) at least 0.5 s long, in seconds.
        var silences: [(start: Double, end: Double)]

        var json: [String: Any] {
            func rounded(_ value: Double) -> Any { value.isFinite ? (value * 10).rounded() / 10 : "-inf" }
            var entry: [String: Any] = [
                "durationSec": (durationSec * 1000).rounded() / 1000,
                "sampleRate": sampleRate,
                "channels": channels,
                "peakDBFS": rounded(peakDB),
                "rmsDBFS": rounded(rmsDB),
                "integratedLUFS": rounded(integratedLUFS),
                "shortTermMaxLUFS": rounded(shortTermMaxLUFS),
                "silences": silences.prefix(50).map { ["startSec": ($0.start * 100).rounded() / 100, "endSec": ($0.end * 100).rounded() / 100] },
            ]
            if let loudnessRangeLU { entry["loudnessRangeLU"] = rounded(loudnessRangeLU) }
            return entry
        }
    }

    enum Failure: LocalizedError {
        case unreadable(String)
        var errorDescription: String? {
            switch self {
            case .unreadable(let message): return message
            }
        }
    }

    /// Two biquads per channel: the K-weighting high shelf and high pass.
    private struct Biquad {
        var b0, b1, b2, a1, a2: Double
        var z1 = 0.0, z2 = 0.0

        mutating func process(_ x: Double) -> Double {
            let y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b2 * x - a2 * y
            return y
        }

        static func shelf(sampleRate: Double) -> Biquad {
            let f0 = 1681.974450955533, gain = 3.999843853973347, q = 0.7071752369554196
            let k = tan(.pi * f0 / sampleRate)
            let vh = pow(10.0, gain / 20.0)
            let vb = pow(vh, 0.4996667741545416)
            let a0 = 1.0 + k / q + k * k
            return Biquad(b0: (vh + vb * k / q + k * k) / a0, b1: 2.0 * (k * k - vh) / a0,
                          b2: (vh - vb * k / q + k * k) / a0, a1: 2.0 * (k * k - 1.0) / a0,
                          a2: (1.0 - k / q + k * k) / a0)
        }

        static func highPass(sampleRate: Double) -> Biquad {
            let f0 = 38.13547087602444, q = 0.5003270373238773
            let k = tan(.pi * f0 / sampleRate)
            let a0 = 1.0 + k / q + k * k
            return Biquad(b0: 1.0 / a0, b1: -2.0 / a0, b2: 1.0 / a0,
                          a1: 2.0 * (k * k - 1.0) / a0, a2: (1.0 - k / q + k * k) / a0)
        }
    }

    /// Reads `url` from `start` for `duration` seconds (all when nil). Runs
    /// off the main thread.
    static func analyze(url: URL, start: Double = 0, duration: Double? = nil) async throws -> Result {
        try await Task.detached(priority: .userInitiated) {
            try analyzeNow(url: url, start: start, duration: duration)
        }.value
    }

    private static func analyzeNow(url: URL, start: Double, duration: Double?) throws -> Result {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw Failure.unreadable("Could not read \(url.lastPathComponent): \(error.localizedDescription)")
        }
        let format = file.processingFormat
        let sampleRate = format.sampleRate
        let channels = Int(format.channelCount)
        let startFrame = AVAudioFramePosition(max(0, start) * sampleRate)
        guard startFrame < file.length else { throw Failure.unreadable("The range starts after the end of the file.") }
        let available = file.length - startFrame
        let total = duration.map { min(available, AVAudioFramePosition($0 * sampleRate)) } ?? available
        file.framePosition = startFrame

        var shelves = (0..<channels).map { _ in Biquad.shelf(sampleRate: sampleRate) }
        var passes = (0..<channels).map { _ in Biquad.highPass(sampleRate: sampleRate) }
        // Mean square of the K-weighted signal per 100 ms step (channels
        // summed with weight 1; surround weights are not needed here).
        let stepFrames = max(1, Int(sampleRate / 10))
        var stepPowers: [Double] = []
        var stepSum = 0.0
        var stepCount = 0
        var peak = 0.0
        var squareSum = 0.0
        // Silence: windows of 50 ms below -60 dBFS.
        let silenceWindow = max(1, Int(sampleRate / 20))
        var windowPeak = 0.0
        var windowCount = 0
        var windowIndex = 0
        var silentWindows: [Bool] = []

        let capacity: AVAudioFrameCount = 65_536
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            throw Failure.unreadable("Could not allocate a buffer.")
        }
        var remaining = total
        while remaining > 0 {
            let toRead = AVAudioFrameCount(min(AVAudioFramePosition(capacity), remaining))
            try file.read(into: buffer, frameCount: toRead)
            let frames = Int(buffer.frameLength)
            if frames == 0 { break }
            guard let data = buffer.floatChannelData else { break }
            for frame in 0..<frames {
                var weighted = 0.0
                var framePeak = 0.0
                for channel in 0..<channels {
                    let x = Double(data[channel][frame])
                    let magnitude = abs(x)
                    if magnitude > framePeak { framePeak = magnitude }
                    squareSum += x * x
                    let y = passes[channel].process(shelves[channel].process(x))
                    weighted += y * y
                }
                if framePeak > peak { peak = framePeak }
                stepSum += weighted
                stepCount += 1
                if stepCount == stepFrames {
                    stepPowers.append(stepSum / Double(stepFrames))
                    stepSum = 0
                    stepCount = 0
                }
                if framePeak > windowPeak { windowPeak = framePeak }
                windowCount += 1
                if windowCount == silenceWindow {
                    silentWindows.append(windowPeak < 0.001)
                    windowPeak = 0
                    windowCount = 0
                    windowIndex += 1
                }
            }
            remaining -= AVAudioFramePosition(frames)
        }

        func lufs(_ power: Double) -> Double { power > 0 ? -0.691 + 10 * log10(power) : -.infinity }
        func blocks(of steps: Int) -> [Double] {
            guard stepPowers.count >= steps else { return [] }
            return (0...(stepPowers.count - steps)).map { index in
                stepPowers[index..<(index + steps)].reduce(0, +) / Double(steps)
            }
        }
        // Integrated: 400 ms blocks every 100 ms, gated.
        let momentary = blocks(of: 4)
        let absolute = momentary.filter { lufs($0) > -70 }
        var integrated = -Double.infinity
        if !absolute.isEmpty {
            let relativeGate = lufs(absolute.reduce(0, +) / Double(absolute.count)) - 10
            let gated = absolute.filter { lufs($0) > relativeGate }
            if !gated.isEmpty { integrated = lufs(gated.reduce(0, +) / Double(gated.count)) }
        }
        // Short-term: 3 s windows.
        let shortTerm = blocks(of: 30)
        let shortTermMax = shortTerm.map(lufs).max() ?? integrated
        // Loudness range (EBU Tech 3342): short-term values gated at -70
        // and -20 LU, 10th to 95th percentile.
        var range: Double?
        let shortAbsolute = shortTerm.filter { lufs($0) > -70 }
        if shortAbsolute.count >= 2 {
            let gate = lufs(shortAbsolute.reduce(0, +) / Double(shortAbsolute.count)) - 20
            let values = shortAbsolute.map(lufs).filter { $0 > gate }.sorted()
            if values.count >= 2 {
                let low = values[Int(Double(values.count - 1) * 0.10)]
                let high = values[Int(Double(values.count - 1) * 0.95)]
                range = high - low
            }
        }
        // Silences of at least 0.5 s.
        var silences: [(Double, Double)] = []
        let windowSec = Double(silenceWindow) / sampleRate
        var runStart: Int?
        for (index, silent) in (silentWindows + [false]).enumerated() {
            if silent, runStart == nil { runStart = index }
            if !silent, let begin = runStart {
                if Double(index - begin) * windowSec >= 0.5 {
                    silences.append((start + Double(begin) * windowSec, start + Double(index) * windowSec))
                }
                runStart = nil
            }
        }
        let frameTotal = Double(total)
        let rms = frameTotal > 0 ? sqrt(squareSum / (frameTotal * Double(channels))) : 0
        return Result(
            durationSec: frameTotal / sampleRate,
            sampleRate: sampleRate,
            channels: channels,
            peakDB: peak > 0 ? 20 * log10(peak) : -.infinity,
            rmsDB: rms > 0 ? 20 * log10(rms) : -.infinity,
            integratedLUFS: integrated,
            shortTermMaxLUFS: shortTermMax,
            loudnessRangeLU: range,
            silences: silences
        )
    }
}
