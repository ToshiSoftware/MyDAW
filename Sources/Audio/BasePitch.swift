import AVFoundation
import Accelerate

/// The pitch a recording is sung or played at, roughly in the middle of its
/// notes. Keeping the formants when the pitch changes needs it.
enum BasePitch {
    /// Where none can be made out: drums, chords.
    static let fallback = 200.0

    private static let longestSpacing = 0.25
    private static let mostSections = 100
    /// Quieter than the loudest section by this (-40 dB) counts as silence.
    private static let quiet: Float = 0.01

    /// The median over sections of that part of the files (in seconds), or
    /// nil when fewer than half of those with sound have a clear pitch. The
    /// same part always gives the same answer.
    static func find(in files: [AVAudioFile], start: Double, duration: Double) throws -> Double? {
        var sections: [(level: Float, frequency: Double?)] = []
        for file in files { sections += try self.sections(of: file, start: start, duration: duration, spacing: longestSpacing) }
        let pitches = pitches(of: sections)
        return pitches.isEmpty ? nil : pitches[pitches.count / 2]
    }

    /// The median pitch of a part that keeps to one note, as shown to the
    /// user; nil also when the pitch moves over more than a semitone and a
    /// half in the middle half of the sections.
    static func steadyPitch(in url: URL, start: Double, duration: Double) -> Double? {
        guard let file = try? AVAudioFile(forReading: url), (1_000...1_000_000).contains(file.processingFormat.sampleRate),
              let sections = try? sections(of: file, start: start, duration: duration, spacing: 0.04) else { return nil }
        let pitches = pitches(of: sections)
        guard !pitches.isEmpty,
              pitches[pitches.count * 3 / 4] / pitches[pitches.count / 4] < pow(2, 1.5 / 12) else { return nil }
        return pitches[pitches.count / 2]
    }

    /// In order; none when fewer than half of the sections with sound have one.
    private static func pitches(of sections: [(level: Float, frequency: Double?)]) -> [Double] {
        guard let loudest = sections.map(\.level).max(), loudest > 0 else { return [] }
        let heard = sections.filter { $0.level >= max(TunerPitchDetector.gate, loudest * quiet) }
        let pitches = heard.compactMap(\.frequency).sorted()
        return pitches.count * 2 >= heard.count ? pitches : []
    }

    private static func sections(
        of file: AVAudioFile, start: Double, duration: Double, spacing: Double
    ) throws -> [(level: Float, frequency: Double?)] {
        let format = file.processingFormat
        // The detector works at about 12 kHz.
        let factor = max(1, Int((format.sampleRate / 12_000).rounded()))
        let detector = TunerPitchDetector(sampleRate: format.sampleRate / Double(factor))
        let filter = lowPass(factor: factor)
        let frames = detector.inputSize * factor + filter.count
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { throw CocoaError(.fileReadUnknown) }

        let first = max(0, Int64(saturating: (start * format.sampleRate).rounded()))
        let last = min(file.length, Int64(saturating: ((start + duration) * format.sampleRate).rounded())) - Int64(frames)
        guard first <= last else { return [] }
        let spacing = max(spacing * format.sampleRate, Double(last - first) / Double(mostSections))
        var mono = [Float](repeating: 0, count: frames)
        var reduced = [Float](repeating: 0, count: detector.inputSize)
        return try stride(from: Double(first), through: Double(last), by: spacing).map { position in
            file.framePosition = Int64(position)
            try file.readFully(into: buffer, frameCount: AVAudioFrameCount(frames))
            guard Int(buffer.frameLength) == frames, let channels = buffer.floatChannelData else { throw CocoaError(.fileReadCorruptFile) }
            vDSP_vclr(&mono, 1, vDSP_Length(frames))
            for channel in 0..<Int(format.channelCount) {
                vDSP_vadd(mono, 1, channels[channel], 1, &mono, 1, vDSP_Length(frames))
            }
            vDSP_desamp(mono, vDSP_Stride(factor), filter, &reduced, vDSP_Length(reduced.count), vDSP_Length(filter.count))
            var level: Float = 0
            vDSP_rmsqv(reduced, 1, &level, vDSP_Length(reduced.count))
            // Broken files hold numbers that are no sound; squared they overflow in the detector.
            guard level < 1_000_000 else { return (0, nil) }
            return (level, detector.detect(reduced, count: reduced.count)?.frequency)
        }
    }

    /// A windowed sinc that lets through up to about 4 kHz.
    private static func lowPass(factor: Int) -> [Float] {
        guard factor > 1 else { return [1] }
        let count = 16 * factor + 1
        let taps = (0..<count).map { index -> Double in
            let x = Double(index - count / 2) * 0.7 / Double(factor)
            let sinc = x == 0 ? 1 : sin(.pi * x) / (.pi * x)
            return sinc * (0.5 - 0.5 * cos(2 * .pi * Double(index) / Double(count - 1)))
        }
        let sum = taps.reduce(0, +)
        return taps.map { Float($0 / sum) }
    }
}
