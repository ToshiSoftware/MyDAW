import Foundation

/// What sets one kind of room apart.
struct AmbientCharacter {
    /// Early reflections for each output (at most `AmbientRoom.maximumTaps`).
    let taps: Int
    /// Level of the last reflection against the first, in dB.
    let slope: Double
    /// Above 1 the reflections crowd toward the start.
    let skew: Double
    /// Low-pass cutoffs of the first, middle and last third of them.
    let cutoffs: (Double, Double, Double)
    /// The tail's length against STUDIO, its treble's against its own, and
    /// its share of the sound.
    let tailLength: Double
    let trebleRatio: Double
    let tailShare: Double

    static func of(_ type: AmbientType) -> AmbientCharacter {
        switch type {
        case .booth:
            return AmbientCharacter(taps: 16, slope: -15, skew: 1, cutoffs: (6_000, 4_000, 2_800),
                                    tailLength: 0.45, trebleRatio: 0.35, tailShare: 0.6)
        case .studio:
            return AmbientCharacter(taps: 24, slope: -10, skew: 1, cutoffs: (10_000, 7_500, 5_500),
                                    tailLength: 1, trebleRatio: 0.5, tailShare: 1)
        case .wood:
            return AmbientCharacter(taps: 24, slope: -9, skew: 1.2, cutoffs: (7_000, 5_000, 3_500),
                                    tailLength: 1.35, trebleRatio: 0.35, tailShare: 1.1)
        case .stone:
            return AmbientCharacter(taps: 24, slope: -5, skew: 1, cutoffs: (16_000, 13_000, 10_000),
                                    tailLength: 2.1, trebleRatio: 0.7, tailShare: 1.35)
        }
    }
}

/// One early reflection on one output.
struct AmbientTap: Equatable {
    /// Seconds after the dry sound.
    let time: Double
    let gain: Double
    /// From the input on the same side, or the opposite one.
    let isNear: Bool
    /// Which third, for the wall's low-pass.
    let band: Int
}

/// A room worked out from the settings: the kernel plays it and the editor
/// draws it. Plain numbers only, so the render thread can make one.
///
/// Against comb filtering the reflections are many and weak, at irregular
/// times that differ between left and right (each drawn from a stretch of
/// time around its turn, from fixed tables), and never within 3 ms of the
/// dry sound. They all have the same sign, as from real walls; mixed signs
/// measured rougher.
struct AmbientRoom: Equatable {
    struct Settings: Equatable {
        var type = AmbientType.studio
        /// 0 ... 1, 0 ... 1, factor, -1 ... 1.
        var size = 0.4
        var mic = 0.3
        var decay = 1.0
        var tone = 0.0
    }

    static let maximumTaps = 24
    static let lines = 8
    static let earliest = 0.003
    /// Longest reflection of any setting, for the memory.
    static let latest = 0.085
    /// The tail's delay lines at SIZE 50, in seconds.
    static let lineSeconds = [0.0131, 0.0163, 0.0197, 0.0223, 0.0269, 0.0299, 0.0337, 0.0371]
    /// Steps a reflection's place is drawn from. Within a single step they
    /// would be too even, which thins the sound below one over the step
    /// (2 kHz in the smallest room).
    private static let spread = 2.5
    static func lineScale(size: Double) -> Double { pow(5, size - 0.5) }

    /// Places (0 ... 1 within a step) and levels (-1 ... 1), left then
    /// right, for each type.
    private static let places: [Double] = noise(seed: 11)
    private static let levels: [Double] = noise(seed: 5_023).map { $0 * 2 - 1 }

    private static func noise(seed: UInt32) -> [Double] {
        var state = seed
        return (0..<(AmbientType.allCases.count * 2 * maximumTaps)).map { _ in
            for _ in 0..<3 { state = state &* 1_664_525 &+ 1_013_904_223 }
            return Double(state >> 8) / Double(1 << 24)
        }
    }

    let settings: Settings
    let character: AmbientCharacter
    let sampleRate: Double
    let first: Double
    let last: Double
    /// Seconds for the tail to fall 60 dB.
    let reverbTime: Double
    /// The tail's part of the energy.
    let tailShare: Double
    private let skew: Double
    /// Makes each side's reflections carry 1 - `tailShare`.
    private var scaleLeft = 1.0
    private var scaleRight = 1.0
    /// What feeds the tail, from the early reflections as heard.
    private(set) var tailFeed = 0.0

    static func == (a: AmbientRoom, b: AmbientRoom) -> Bool {
        a.settings == b.settings && a.sampleRate == b.sampleRate
    }

    init(_ settings: Settings, sampleRate: Double) {
        self.settings = settings
        self.sampleRate = sampleRate
        character = AmbientCharacter.of(settings.type)
        // SIZE: walls about 2 x 2.5 m to 12 x 18 m. A close microphone
        // hears the first reflection late after the source, a distant one
        // soon after it and the rest closer together.
        first = max(Self.earliest, 3 * pow(4, settings.size) * (1.3 - 0.6 * settings.mic) / 1_000)
        last = 15 * pow(80.0 / 15, settings.size) / 1_000
        reverbTime = 0.12 * pow(5, settings.size) * character.tailLength * settings.decay
        tailShare = min(0.75, (0.15 + 0.4 * settings.mic) * character.tailShare)
        skew = character.skew * (0.9 + 0.3 * settings.mic)

        let weights = (weight(band: 0).squareRoot(), weight(band: 1).squareRoot(), weight(band: 2).squareRoot())
        scaleLeft = ((1 - tailShare) / reflectedEnergy(side: 0, weights)).squareRoot()
        scaleRight = ((1 - tailShare) / reflectedEnergy(side: 1, weights)).squareRoot()
        tailFeed = (tailShare / (1 - tailShare) / tailEnergy()).squareRoot()
    }

    /// Reflection `index` on output `side` (0 left, 1 right).
    func tap(side: Int, _ index: Int) -> AmbientTap {
        let entry = (settings.type.rawValue * 2 + side) * Self.maximumTaps + index
        var position = (Double(index) + 0.5 + Self.spread * (Self.places[entry] - 0.5)) / Double(character.taps)
        // Folded back at the ends.
        position = abs(position)
        if position > 1 { position = 2 - position }
        // The first few come from the near side, then the sides mix.
        let isNear = index < 3 || index % 2 == 0
        let decibels = character.slope * position + 2 * Self.levels[entry] - (isNear ? 0 : 2)
        return AmbientTap(time: first + (last - first) * pow(position, skew),
                          gain: pow(10, decibels / 20) * (side == 0 ? scaleLeft : scaleRight),
                          isNear: isNear, band: min(2, Int(position * 3)))
    }

    /// One-pole coefficient of a third's low-pass.
    func coefficient(band: Int) -> Double {
        let cutoffs = character.cutoffs
        let cutoff = (band == 0 ? cutoffs.0 : (band == 1 ? cutoffs.1 : cutoffs.2)) * pow(2, 1.5 * settings.tone)
        return 1 - exp(-2 * .pi * min(cutoff, sampleRate * 0.45) / sampleRate)
    }

    /// Delay of a tail line in samples.
    func lineDelay(_ line: Int) -> Int {
        Int((Self.lineSeconds[line] * Self.lineScale(size: settings.size) * sampleRate).rounded())
    }

    /// Gain and one-pole feedback for a line: RT at low frequencies, a
    /// shorter time in the treble.
    func loop(_ line: Int) -> (gain: Double, pole: Double) {
        let passes = Double(lineDelay(line)) / sampleRate / reverbTime
        let ratio = min(max(character.trebleRatio * pow(2, 0.7 * settings.tone), 0.15), 0.95)
        let gain = pow(10, -3 * passes)
        let treble = pow(10, -3 * passes / ratio)
        return (gain, (gain - treble) / (gain + treble))
    }

    // MARK: Loudness

    /// Mean over 200 Hz to 6 kHz (equal steps of pitch), where most sources lie.
    private func mean(_ value: (Double) -> Double) -> Double {
        var sum = 0.0
        for step in 0..<12 { sum += value(200 * pow(30, (Double(step) + 0.5) / 12)) }
        return sum / 12
    }

    private func onePolePower(_ pole: Double, _ frequency: Double) -> Double {
        let numerator = (1 - pole) * (1 - pole)
        return numerator / (1 - 2 * pole * cos(2 * .pi * frequency / sampleRate) + pole * pole)
    }

    private func weight(band: Int) -> Double {
        let pole = 1 - coefficient(band: band)
        return mean { onePolePower(pole, $0) }
    }

    /// How far two reflections add up (1) or are independent (0), by the
    /// time between them in steps of 10 us, up to 10 ms.
    private static let overlap: [Double] = (0...1_000).map { step in
        var sum = 0.0
        for index in 0..<400 {
            let frequency = 200 * pow(30, (Double(index) + 0.5) / 400)
            sum += cos(2 * .pi * frequency * Double(step) * 1e-5)
        }
        return sum / 400
    }

    /// The energy of one side's reflections together, over the same range
    /// as `mean`. Close ones add up, so counting each alone is up to 3 dB off.
    private func reflectedEnergy(side: Int, _ weights: (Double, Double, Double)) -> Double {
        func level(_ tap: AmbientTap) -> Double {
            tap.gain * (tap.band == 0 ? weights.0 : (tap.band == 1 ? weights.1 : weights.2))
        }
        var energy = 0.0
        for index in 0..<character.taps {
            let tap = self.tap(side: side, index)
            let one = level(tap)
            energy += one * one
            for other in 0..<index {
                let second = self.tap(side: side, other)
                let step = Int(abs(tap.time - second.time) * 1e5)
                if step <= 1_000 { energy += 2 * one * level(second) * Self.overlap[step] }
            }
        }
        return energy
    }

    /// The tail's energy for one unit fed to each side.
    private func tailEnergy() -> Double {
        mean { frequency in
            var kept = 0.0
            for line in 0..<Self.lines {
                let loop = self.loop(line)
                kept += loop.gain * loop.gain * onePolePower(loop.pole, frequency)
            }
            kept /= Double(Self.lines)
            return kept / (1 - kept)
        }
    }

    // MARK: For the editor

    /// Width and depth of the floor in metres, roughly.
    static func floorPlan(size: Double) -> (width: Double, depth: Double) {
        (2 * pow(6, size), 2.5 * pow(7.2, size))
    }

    /// The tail's level `seconds` after the dry sound, in dB, as the energy
    /// in one step between reflections (to draw beside them).
    func tailLevel(at seconds: Double) -> Double {
        let step = (last - first) / Double(character.taps)
        let density = tailShare * log(1e6) / reverbTime * step
        return 10 * log10(density) - 60 * (seconds - first) / reverbTime
    }
}
