import Foundation

/// One tempo of the song, from `tick` on. A gradual one moves to the next
/// point's tempo in a straight line over the beats (rit., accel.); the last
/// point's tempo is constant whatever it says.
public struct TempoPoint: Hashable, Sendable, Codable {
    public var tick: Int
    /// Quarter notes per minute.
    public var bpm: Double
    public var isGradual: Bool

    public init(tick: Int, bpm: Double, isGradual: Bool = false) {
        self.tick = MIDITiming.clamped(max(0, tick))
        self.bpm = TempoMap.clampedBPM(bpm)
        self.isGradual = isGradual
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            tick: try values.decode(Int.self, forKey: .tick),
            bpm: try values.decode(Double.self, forKey: .bpm),
            isGradual: try values.decodeIfPresent(Bool.self, forKey: .isGradual) ?? false
        )
    }
}

/// A time signature from the start of a bar on. It is kept by bar number, so
/// it stays at its bar when an earlier one changes.
public struct MeterChange: Hashable, Sendable, Codable {
    /// Counted from 0.
    public var bar: Int
    public var meter: MusicalMeter

    public init(bar: Int, meter: MusicalMeter) {
        self.bar = max(0, min(TempoMap.maximumBar, bar))
        self.meter = meter
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            bar: try values.decode(Int.self, forKey: .bar),
            meter: try values.decode(MusicalMeter.self, forKey: .meter)
        )
    }
}

/// The tempos and time signatures of the song: the only place that turns
/// ticks into seconds, bars and beats, and back. A length converts
/// differently depending on where it is, so convert its start and its end.
public struct TempoMap: Hashable, Sendable {
    public static let bpmRange = 20.0...400.0
    static let maximumBar = 1_000_000

    public static func clampedBPM(_ bpm: Double) -> Double {
        bpm.isFinite ? max(bpmRange.lowerBound, min(bpmRange.upperBound, bpm)) : 120.0
    }

    /// In order, one per tick, the first at tick 0.
    public let tempos: [TempoPoint]
    /// In order, one per bar, the first at bar 0.
    public let meters: [MeterChange]

    /// Where each tempo starts in seconds, and each meter in ticks.
    private let tempoSeconds: [Double]
    private let meterTicks: [Int]

    public init(bpm: Double = 120.0, meter: MusicalMeter = .common) {
        self.init(tempos: [TempoPoint(tick: 0, bpm: bpm)], meters: [MeterChange(bar: 0, meter: meter)])
    }

    /// Takes the lists in any order. Of two at one place the later in the
    /// list counts; what is missing at the start is filled in.
    public init(tempos: [TempoPoint], meters: [MeterChange]) {
        var tempoByTick: [Int: TempoPoint] = [:]
        for point in tempos { tempoByTick[point.tick] = point }
        var points = tempoByTick.values.sorted { $0.tick < $1.tick }
        if points.first?.tick != 0 {
            points.insert(TempoPoint(tick: 0, bpm: points.first?.bpm ?? 120.0), at: 0)
        }
        var meterByBar: [Int: MeterChange] = [:]
        for change in meters { meterByBar[change.bar] = change }
        var changes = meterByBar.values.sorted { $0.bar < $1.bar }
        if changes.first?.bar != 0 {
            changes.insert(MeterChange(bar: 0, meter: .common), at: 0)
        }
        self.tempos = points
        self.meters = changes

        var seconds = [0.0]
        for index in points.indices.dropLast() {
            seconds.append(seconds[index] + Self.sectionSeconds(
                beats: Double(points[index + 1].tick - points[index].tick) / Double(MIDITiming.ticksPerBeat),
                from: points[index],
                to: points[index + 1]
            ))
        }
        tempoSeconds = seconds
        var ticks = [0]
        for index in changes.indices.dropLast() {
            let bars = changes[index + 1].bar - changes[index].bar
            ticks.append(MIDITiming.clamped(ticks[index] + bars * changes[index].meter.ticksPerBar))
        }
        meterTicks = ticks
    }

    /// One tempo and one time signature for the whole song.
    public var isConstant: Bool { tempos.count == 1 && meters.count == 1 }
    public var hasOneTempo: Bool { tempos.count == 1 }
    /// At the start of the song.
    public var startBPM: Double { tempos[0].bpm }
    public var startMeter: MusicalMeter { meters[0].meter }

    // MARK: Tempo

    /// BPM gained per beat after `point`, 0 where the tempo is constant.
    private static func slope(from point: TempoPoint, to next: TempoPoint?) -> Double {
        guard point.isGradual, let next, next.tick > point.tick else { return 0 }
        return (next.bpm - point.bpm) * Double(MIDITiming.ticksPerBeat) / Double(next.tick - point.tick)
    }

    /// BPM gained per beat after tempo `index`.
    func slope(ofTempo index: Int) -> Double { Self.slope(from: tempos[index], to: next(index)) }

    /// Seconds that `beats` after `point` take.
    private static func sectionSeconds(beats: Double, from point: TempoPoint, to next: TempoPoint?) -> Double {
        let slope = slope(from: point, to: next)
        let gain = slope * beats / point.bpm
        guard slope != 0, gain != 0 else { return beats * 60.0 / point.bpm }
        // log1p keeps nearly equal tempos exact.
        return 60.0 / slope * log1p(gain)
    }

    private static func sectionBeats(seconds: Double, from point: TempoPoint, to next: TempoPoint?) -> Double {
        let slope = slope(from: point, to: next)
        guard slope != 0 else { return seconds * point.bpm / 60.0 }
        return point.bpm / slope * expm1(slope * seconds / 60.0)
    }

    /// Index of the last element at or before `value` (0 before the first).
    private static func index<T: Comparable>(of value: T, in starts: [T]) -> Int {
        var low = 0
        var high = starts.count
        while high - low > 1 {
            let middle = (low + high) / 2
            if starts[middle] <= value { low = middle } else { high = middle }
        }
        return low
    }

    private func tempoIndex(atTick tick: Double) -> Int {
        var low = 0
        var high = tempos.count
        while high - low > 1 {
            let middle = (low + high) / 2
            if Double(tempos[middle].tick) <= tick { low = middle } else { high = middle }
        }
        return low
    }

    private func next(_ index: Int) -> TempoPoint? {
        index + 1 < tempos.count ? tempos[index + 1] : nil
    }

    public func seconds(atTick tick: Int) -> Double { seconds(atTick: Double(tick)) }

    /// Before the start of the song the first tempo goes on backwards.
    public func seconds(atTick tick: Double) -> Double {
        if tempos.count == 1 || tick <= 0 {
            return tick / Double(MIDITiming.ticksPerBeat) * 60.0 / tempos[0].bpm
        }
        let index = tempoIndex(atTick: tick)
        return tempoSeconds[index] + Self.sectionSeconds(
            beats: (tick - Double(tempos[index].tick)) / Double(MIDITiming.ticksPerBeat),
            from: tempos[index],
            to: next(index)
        )
    }

    /// The exact place, between ticks too.
    public func ticks(atSeconds seconds: Double) -> Double {
        if tempos.count == 1 || seconds <= 0 {
            return seconds * tempos[0].bpm / 60.0 * Double(MIDITiming.ticksPerBeat)
        }
        let index = Self.index(of: seconds, in: tempoSeconds)
        return Double(tempos[index].tick) + Self.sectionBeats(
            seconds: seconds - tempoSeconds[index],
            from: tempos[index],
            to: next(index)
        ) * Double(MIDITiming.ticksPerBeat)
    }

    /// The nearest whole tick.
    public func tick(atSeconds seconds: Double) -> Int {
        MIDITiming.clamped(Int(Int64(saturating: ticks(atSeconds: seconds).rounded())))
    }

    /// Quarter-note beats, as the punch range, song range and chords count.
    public func seconds(atBeat beat: Double) -> Double {
        seconds(atTick: beat * Double(MIDITiming.ticksPerBeat))
    }

    public func beat(atSeconds seconds: Double) -> Double {
        ticks(atSeconds: seconds) / Double(MIDITiming.ticksPerBeat)
    }

    /// The tempo point whose section holds `tick`.
    public func tempoPoint(atTick tick: Int) -> TempoPoint { tempos[tempoIndex(atTick: Double(tick))] }

    public func bpm(atTick tick: Double) -> Double {
        let index = tempoIndex(atTick: tick)
        let point = tempos[index]
        let slope = Self.slope(from: point, to: next(index))
        guard slope != 0, tick > Double(point.tick) else { return point.bpm }
        return point.bpm + slope * (tick - Double(point.tick)) / Double(MIDITiming.ticksPerBeat)
    }

    public func bpm(atSeconds seconds: Double) -> Double {
        tempos.count == 1 ? tempos[0].bpm : bpm(atTick: ticks(atSeconds: seconds))
    }

    // MARK: Bars and beats

    /// A bar, and where it starts.
    public struct Bar: Hashable, Sendable {
        /// Counted from 0.
        public let index: Int
        public let startTick: Int
        public let meter: MusicalMeter
        public var endTick: Int { startTick + meter.ticksPerBar }
    }

    /// The bar that holds `tick` (the first bar before the song).
    public func bar(atTick tick: Int) -> Bar {
        let tick = max(0, tick)
        let index = Self.index(of: tick, in: meterTicks)
        let meter = meters[index].meter
        let bars = (tick - meterTicks[index]) / meter.ticksPerBar
        return Bar(index: meters[index].bar + bars, startTick: meterTicks[index] + bars * meter.ticksPerBar, meter: meter)
    }

    public func bar(_ number: Int) -> Bar {
        // More bars than `maximumTicks` holds, so a loop over the bars always
        // gets on.
        let number = max(0, min(MIDITiming.maximumTicks, number))
        let index = Self.index(of: number, in: meters.map(\.bar))
        let meter = meters[index].meter
        return Bar(index: number, startTick: meterTicks[index] + (number - meters[index].bar) * meter.ticksPerBar, meter: meter)
    }

    public func meter(atTick tick: Int) -> MusicalMeter {
        meters[Self.index(of: max(0, tick), in: meterTicks)].meter
    }

    /// The time signature change whose section holds `tick`.
    public func meterChange(atTick tick: Int) -> MeterChange {
        meters[Self.index(of: max(0, tick), in: meterTicks)]
    }

    // MARK: Note grid

    /// The grid of `step` ticks begins again where a time signature does, so
    /// it stays on the bars after, say, a single bar of 7/8. This is its line
    /// at or before `tick`.
    public func gridLine(atOrBeforeTick tick: Int, step: Int) -> Int {
        let origin = meterTicks[Self.index(of: max(0, tick), in: meterTicks)]
        return origin + max(0, tick - origin) / step * step
    }

    public func gridLine(afterTick tick: Int, step: Int) -> Int {
        let index = Self.index(of: max(0, tick), in: meterTicks)
        let line = gridLine(atOrBeforeTick: tick, step: step) + step
        return index + 1 < meterTicks.count ? min(line, meterTicks[index + 1]) : line
    }

    public func gridLine(nearestToTick tick: Int, step: Int) -> Int {
        guard tick > 0 else { return 0 }
        let before = gridLine(atOrBeforeTick: tick, step: step)
        let after = gridLine(afterTick: tick, step: step)
        return tick - before < after - tick ? before : after
    }

    /// The line nearest to `tick` when every second line of each bar is late,
    /// by `swing` percent of a step (0: straight, 33: as triplets, 50:
    /// dotted). A bar's last line without a partner, and a grid that does not
    /// fit the bar, stay straight.
    public func gridLine(nearestToTick tick: Int, step: Int, swing: Int) -> Int {
        let bar = bar(atTick: tick)
        guard swing > 0, tick > 0, bar.meter.ticksPerBar % step == 0 else {
            return gridLine(nearestToTick: tick, step: step)
        }
        let pair = bar.startTick + (tick - bar.startTick) / (2 * step) * 2 * step
        guard pair + 2 * step <= bar.endTick else { return gridLine(nearestToTick: tick, step: step) }
        // 33 is a third: exactly on the triplet.
        let delay = swing == 33 ? Double(step) / 3 : Double(step * min(50, swing)) / 100
        let late = pair + step + Int(delay.rounded())
        let next = pair + 2 * step
        if tick < late { return tick - pair < late - tick ? pair : late }
        return tick - late < next - tick ? late : next
    }

    /// The start of the bar that holds `tick`.
    public func barStart(atTick tick: Int) -> Int { bar(atTick: tick).startTick }

    /// The first bar line at or after `tick`.
    public func barEnd(atTick tick: Int) -> Int {
        let bar = bar(atTick: tick)
        return tick <= bar.startTick ? bar.startTick : bar.endTick
    }

    /// Zero-based bar, beat in the bar, and tick in the beat of `tick`.
    public func position(ofTick tick: Int) -> (bar: Int, beat: Int, tick: Int) {
        let tick = max(0, tick)
        let bar = bar(atTick: tick)
        let rest = tick - bar.startTick
        return (bar.index, rest / bar.meter.ticksPerBeat, rest % bar.meter.ticksPerBeat)
    }

    /// The tick of a zero-based bar and beat; beats past the bar's end run on
    /// at its beat length.
    public func tick(bar number: Int, beat: Int) -> Int {
        let bar = bar(number)
        return bar.startTick + beat * bar.meter.ticksPerBeat
    }

    /// The same place that many bars on (or back, below 0 before the song):
    /// as far into its bar, at most to that bar's end.
    public func ticks(_ ticks: Double, movedByBars count: Int) -> Double {
        let here = bar(atTick: Int(saturating: ticks))
        let target = here.index + count
        guard target >= 0 else { return ticks - Double(here.startTick) + Double(target * bar(0).meter.ticksPerBar) }
        let there = bar(target)
        return Double(there.startTick) + min(ticks - Double(here.startTick), Double(there.meter.ticksPerBar))
    }

    /// The beat of the time signature nearest to `tick`.
    public func nearestBeat(toTick tick: Double) -> Int {
        guard tick > 0 else { return 0 }
        let bar = bar(atTick: Int(Int64(saturating: tick.rounded(.down))))
        let unit = Double(bar.meter.ticksPerBeat)
        return bar.startTick + Int(((tick - Double(bar.startTick)) / unit).rounded()) * bar.meter.ticksPerBeat
    }

    /// One beat of the time signature.
    public struct Beat: Hashable, Sendable {
        public let tick: Int
        /// Counted from 0.
        public let bar: Int
        public let beat: Int
        public let meter: MusicalMeter
        public var isBarStart: Bool { beat == 0 }
    }

    /// The first beat at or after `tick`.
    public func beat(atOrAfterTick tick: Int) -> Beat {
        let bar = bar(atTick: tick)
        let unit = bar.meter.ticksPerBeat
        let beat = (max(0, tick) - bar.startTick + unit - 1) / unit
        if beat < bar.meter.beatsPerBar {
            return Beat(tick: bar.startTick + beat * unit, bar: bar.index, beat: beat, meter: bar.meter)
        }
        return Beat(tick: bar.endTick, bar: bar.index + 1, beat: 0, meter: meter(atTick: bar.endTick))
    }

    public func beat(after beat: Beat) -> Beat {
        self.beat(atOrAfterTick: beat.tick + 1)
    }

    // MARK: Changing it

    /// The same song with another tempo and time signature at its start.
    public func withStart(bpm: Double? = nil, meter: MusicalMeter? = nil) -> TempoMap {
        var tempos = tempos
        var meters = meters
        if let bpm { tempos[0].bpm = Self.clampedBPM(bpm) }
        if let meter { meters[0].meter = meter }
        return TempoMap(tempos: tempos, meters: meters)
    }
}

// MARK: - On the render thread

/// A tempo map as plain memory, for the render thread: made and freed on the
/// main thread, never changed in between, and read without locks, reference
/// counts or allocations.
struct RenderTempoTable {
    /// Numbers per section.
    private static let tempoFields = 4
    private static let meterFields = 3

    let address: Int64

    /// [tempo count, meter count, then per tempo: start in seconds, start in
    /// quarter notes, BPM, BPM gained per quarter note; per meter: start in
    /// quarter notes, beats per bar, beat unit].
    init(_ map: TempoMap) {
        let count = 2 + map.tempos.count * Self.tempoFields + map.meters.count * Self.meterFields
        let values = UnsafeMutablePointer<Double>.allocate(capacity: count)
        values[0] = Double(map.tempos.count)
        values[1] = Double(map.meters.count)
        var offset = 2
        for (index, point) in map.tempos.enumerated() {
            values[offset] = map.seconds(atTick: point.tick)
            values[offset + 1] = Double(point.tick) / Double(MIDITiming.ticksPerBeat)
            values[offset + 2] = point.bpm
            values[offset + 3] = map.slope(ofTempo: index)
            offset += Self.tempoFields
        }
        for change in map.meters {
            values[offset] = Double(map.bar(change.bar).startTick) / Double(MIDITiming.ticksPerBeat)
            values[offset + 1] = Double(change.meter.beatsPerBar)
            values[offset + 2] = Double(change.meter.beatUnit)
            offset += Self.meterFields
        }
        address = Int64(Int(bitPattern: values))
    }

    static func free(address: Int64) {
        UnsafeMutablePointer<Double>(bitPattern: Int(address))?.deallocate()
    }

    struct Position {
        var bpm = 120.0
        /// Quarter notes from the start of the song.
        var beat = 0.0
        var beatsPerBar = 4.0
        var beatUnit = 4.0
        /// Where the bar starts, in quarter notes.
        var downbeat = 0.0
    }

    static func position(atSeconds seconds: Double, in address: Int64) -> Position {
        var result = Position()
        guard let values = UnsafePointer<Double>(bitPattern: Int(address)) else { return result }
        let tempoCount = Int(values[0])
        let meterCount = Int(values[1])

        /// The last section starting at or before `value`.
        func section(_ base: UnsafePointer<Double>, _ count: Int, _ stride: Int, _ value: Double) -> UnsafePointer<Double> {
            var low = 0
            var high = count
            while high - low > 1 {
                let middle = (low + high) / 2
                if base[middle * stride] <= value { low = middle } else { high = middle }
            }
            return base + low * stride
        }

        let tempo = section(values + 2, tempoCount, tempoFields, seconds)
        let elapsed = seconds - tempo[0]
        if tempo[3] == 0 || elapsed <= 0 {
            result.bpm = tempo[2]
            result.beat = tempo[1] + elapsed * tempo[2] / 60
        } else {
            let gain = expm1(tempo[3] * elapsed / 60)
            result.bpm = tempo[2] * (1 + gain)
            result.beat = tempo[1] + tempo[2] / tempo[3] * gain
        }
        let meter = section(values + 2 + tempoCount * tempoFields, meterCount, meterFields, result.beat)
        result.beatsPerBar = meter[1]
        result.beatUnit = meter[2]
        let bar = meter[1] * 4 / meter[2]
        result.downbeat = meter[0] + ((result.beat - meter[0]) / bar).rounded(.down) * bar
        return result
    }
}

// MARK: - In the project file

/// The song's tempo and time signature changes. Left out of a project that
/// has none: its `bpm` and `meter` say it all, as before V6.0.
public struct TempoMapDocument: Codable {
    public let tempos: [TempoPoint]
    public let meters: [MeterChange]

    public init?(_ map: TempoMap) {
        guard !map.isConstant else { return nil }
        tempos = map.tempos
        meters = map.meters
    }

    public var map: TempoMap {
        // An edited file can hold a time signature MyDAW cannot select.
        TempoMap(tempos: tempos, meters: meters.filter { $0.meter.isSelectable })
    }
}
