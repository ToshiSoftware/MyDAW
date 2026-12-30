import Foundation

/// A Standard MIDI File (format 0 or 1) read into MyDAW's tick resolution.
/// Notes and events keep their absolute positions from the file's start.
struct StandardMIDIFile {
    struct Track {
        var name: String?
        var notes: [MIDINote] = []
        var events: [MIDIChannelEvent] = []

        var isEmpty: Bool { notes.isEmpty && events.isEmpty }
        var firstTick: Int? { (notes.map(\.startTick) + events.map(\.tick)).min() }
        var lastTick: Int? { (notes.map(\.endTick) + events.map(\.tick)).max() }
    }

    enum ReadError: LocalizedError {
        case notMIDI
        case unsupportedTiming
        case damaged

        var errorDescription: String? {
            switch self {
            case .notMIDI: return String(localized: "The file is not a Standard MIDI File.")
            case .unsupportedTiming: return String(localized: "MIDI files timed in SMPTE frames are not supported.")
            case .damaged: return String(localized: "The MIDI file is damaged.")
            }
        }
    }

    var format = 0
    /// Tracks that hold notes or channel events (a format-1 tempo track is
    /// left out). A format-0 file using several channels is split into one
    /// track per channel.
    var tracks: [Track] = []
    /// Every tempo in the file, in order, one per tick.
    private(set) var tempos: [TempoPoint] = []
    /// Every time signature in the file, each at the nearest bar line.
    private(set) var meters: [MeterChange] = []
    /// The first tempo in the file (BPM), if any.
    var tempo: Double? { tempos.first?.bpm }
    var meter: MusicalMeter? { meters.first?.meter }
    /// The time signatures for a project: up to the first that MyDAW cannot
    /// select, as the bars after it would be wrong.
    var selectableMeters: [MeterChange] { Array(meters.prefix { $0.meter.isSelectable }) }

    init(contentsOf url: URL) throws {
        try self.init(data: Data(contentsOf: url))
    }

    init(data: Data) throws {
        var reader = ByteReader(bytes: [UInt8](data))
        guard reader.readTag() == "MThd" else { throw ReadError.notMIDI }
        let headerLength = Int(try reader.readUInt32())
        format = Int(try reader.readUInt16())
        let trackCount = Int(try reader.readUInt16())
        let division = Int(try reader.readUInt16())
        guard division & 0x8000 == 0 else { throw ReadError.unsupportedTiming }
        guard division > 0 else { throw ReadError.damaged }
        try reader.skip(headerLength - 6)

        let scale = { (tick: Int) -> Int in
            Int((Double(tick) * Double(MIDITiming.ticksPerBeat) / Double(division)).rounded())
        }
        var parsed: [Track] = []
        var conductor = Conductor()
        for _ in 0..<trackCount {
            // Chunks other than MTrk are skipped, as the format requires.
            guard let tag = reader.readTag() else { break }
            let length = Int(try reader.readUInt32())
            guard tag == "MTrk" else {
                try reader.skip(length)
                continue
            }
            let chunk = try reader.slice(length)
            parsed.append(try Self.readTrack(chunk, scale: scale, conductor: &conductor))
        }

        tempos = conductor.orderedTempos
        meters = conductor.orderedMeters

        if format == 0, let track = parsed.first {
            let channels = Set(track.notes.map(\.channel) + track.events.map(\.channel))
            if channels.count > 1 {
                parsed = channels.sorted().map { channel in
                    Track(
                        name: track.name.map { "\($0) Ch\(channel + 1)" } ?? "Ch\(channel + 1)",
                        notes: track.notes.filter { $0.channel == channel },
                        events: track.events.filter { $0.channel == channel }
                    )
                }
            }
        }
        tracks = parsed.filter { !$0.isEmpty }
    }

    /// The tempos and time signatures met while reading, at MyDAW's ticks.
    private struct Conductor {
        var tempos: [(tick: Int, bpm: Double)] = []
        var meters: [(tick: Int, meter: MusicalMeter)] = []

        /// A file is at 120 BPM and 4/4 until it says otherwise.
        var orderedTempos: [TempoPoint] {
            var points: [TempoPoint] = []
            // Equal ticks keep the file's order; the later one counts.
            for (_, tempo) in tempos.enumerated().sorted(by: { ($0.element.tick, $0.offset) < ($1.element.tick, $1.offset) }) {
                if points.isEmpty, tempo.tick > 0 { points.append(TempoPoint(tick: 0, bpm: 120)) }
                if points.last?.tick == tempo.tick { points.removeLast() }
                if points.last?.bpm != tempo.bpm { points.append(TempoPoint(tick: tempo.tick, bpm: tempo.bpm)) }
            }
            return points
        }

        var orderedMeters: [MeterChange] {
            var changes: [MeterChange] = []
            // The last time signature met, also when it only repeats the one before.
            var start = 0
            var bar = 0
            for (_, item) in meters.enumerated().sorted(by: { ($0.element.tick, $0.offset) < ($1.element.tick, $1.offset) }) {
                if changes.isEmpty, item.tick > 0 { changes.append(MeterChange(bar: 0, meter: .common)) }
                guard let last = changes.last else {
                    changes.append(MeterChange(bar: 0, meter: item.meter))
                    continue
                }
                let length = last.meter.ticksPerBar
                let bars = (max(0, item.tick - start) + length / 2) / length
                if bars == 0 { changes.removeLast() }
                start += bars * length
                bar += bars
                if changes.last?.meter != item.meter { changes.append(MeterChange(bar: bar, meter: item.meter)) }
            }
            return changes
        }
    }

    private static func readTrack(
        _ bytes: ByteReader,
        scale: (Int) -> Int,
        conductor: inout Conductor
    ) throws -> Track {
        var reader = bytes
        var track = Track()
        var tick = 0
        var runningStatus: UInt8 = 0
        // Open notes by channel and pitch, oldest first.
        var open: [Int: [(tick: Int, velocity: UInt8)]] = [:]

        func close(channel: UInt8, pitch: UInt8, at endTick: Int) {
            let key = Int(channel) << 7 | Int(pitch)
            guard var starts = open[key], !starts.isEmpty else { return }
            let start = starts.removeFirst()
            open[key] = starts
            track.notes.append(MIDINote(
                startTick: scale(start.tick),
                lengthTicks: max(1, scale(endTick) - scale(start.tick)),
                pitch: pitch,
                velocity: start.velocity,
                channel: channel
            ))
        }

        while !reader.isAtEnd {
            tick += try reader.readVariableLength()
            var status = try reader.readByte()
            if status == 0xFF {
                let type = try reader.readByte()
                let data = try reader.slice(try reader.readVariableLength())
                switch type {
                case 0x03 where track.name == nil:
                    let name = String(decoding: data.remaining, as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
                    track.name = name.isEmpty ? nil : name
                case 0x51 where data.count >= 3:
                    let bytes = Array(data.remaining)
                    let microseconds = Int(bytes[0]) << 16 | Int(bytes[1]) << 8 | Int(bytes[2])
                    if microseconds > 0 {
                        // 120.5 BPM is written as 497925 µs: read it back as it was.
                        let exact = 60_000_000.0 / Double(microseconds)
                        let rounded = (exact * 100).rounded() / 100
                        let isSame = Int((60_000_000.0 / rounded).rounded()) == microseconds
                        conductor.tempos.append((scale(tick), isSame ? rounded : exact))
                    }
                case 0x58 where data.count >= 2 && data.remaining.first != 0:
                    let bytes = Array(data.remaining)
                    conductor.meters.append((scale(tick), MusicalMeter(beatsPerBar: Int(bytes[0]), beatUnit: 1 << min(6, Int(bytes[1])))))
                default:
                    break
                }
                continue
            }
            if status == 0xF0 || status == 0xF7 {
                try reader.skip(try reader.readVariableLength())
                continue
            }
            if status < 0x80 {
                // Running status: this byte is the first data byte.
                guard runningStatus != 0 else { throw ReadError.damaged }
                status = runningStatus
                reader.rewind(1)
            } else {
                runningStatus = status
            }
            let kind = status & 0xF0
            let channel = status & 0x0F
            let data1 = try reader.readByte() & 0x7F
            let data2 = kind == 0xC0 || kind == 0xD0 ? 0 : try reader.readByte() & 0x7F
            switch kind {
            case 0x90 where data2 > 0:
                open[Int(channel) << 7 | Int(data1), default: []].append((tick, data2))
            case 0x80, 0x90:
                close(channel: channel, pitch: data1, at: tick)
            default:
                track.events.append(MIDIChannelEvent(tick: scale(tick), status: status, data1: data1, data2: data2))
            }
        }
        // Notes never released end with the track.
        for key in open.keys.sorted() {
            while open[key]?.isEmpty == false {
                close(channel: UInt8(key >> 7), pitch: UInt8(key & 0x7F), at: tick)
            }
        }
        track.notes.sort { ($0.startTick, $0.pitch) < ($1.startTick, $1.pitch) }
        return track
    }
}

// MARK: - Writing

extension StandardMIDIFile {
    /// One track to write: messages at file ticks (MyDAW's own resolution).
    struct OutputTrack {
        var name: String
        /// At one tick note-offs go first (order 0), then controllers (1),
        /// then note-ons (2), as in playback (`MIDIPlaybackPlan`).
        private(set) var messages: [(tick: Int, order: Int, bytes: [UInt8])] = []
        private(set) var noteCount = 0
        /// Where the track ends: the end of its last clip.
        private(set) var endTick = 0

        init(name: String) {
            self.name = name
        }

        /// Adds what the clip plays: its unmuted notes, cut at the clip's
        /// end, and its events. Timeline tick `origin` is the file's start.
        @MainActor
        mutating func add(_ clip: MIDIClip, origin: Int) {
            let contentEnd = clip.contentOffsetTicks + clip.lengthTicks
            for note in clip.audibleNotes where !note.isMuted {
                let on = clip.timelineTick(ofContentTick: note.startTick) - origin
                let off = min(clip.timelineTick(ofContentTick: note.endTick), clip.endTick) - origin
                messages.append((on, 2, [0x90 | note.channel, note.pitch, note.velocity]))
                messages.append((max(on + 1, off), 0, [0x80 | note.channel, note.pitch, 0x40]))
                noteCount += 1
            }
            for event in clip.events where event.tick >= clip.contentOffsetTicks && event.tick < contentEnd {
                let bytes = [event.status, event.data1, event.data2]
                messages.append((clip.timelineTick(ofContentTick: event.tick) - origin, 1, Array(bytes.prefix(event.byteCount))))
            }
            endTick = max(endTick, clip.endTick - origin)
        }
    }

    /// A file of the one track, with the tempos and time signatures up to its
    /// end in it. The file starts at the song's tick `origin`. Format 1 keeps
    /// a track using several channels in one piece when read again.
    static func data(_ track: OutputTrack, format: UInt8, tempoMap: TempoMap, origin: Int = 0) -> Data {
        header(format: format) + chunk(track, conductor: conductorEvents(tempoMap, origin: origin, length: track.endTick))
    }

    private static func header(format: UInt8) -> Data {
        let division = MIDITiming.ticksPerBeat
        return Data("MThd".utf8) + Data([
            0, 0, 0, 6, 0, format,
            0, 1,
            UInt8(division >> 8), UInt8(division & 0xFF),
        ])
    }

    /// A 1/16 note: a MIDI file has no gradual tempo, so one is written as
    /// steps this long.
    private static let rampStep = MIDITiming.ticksPerBeat / 4

    private static func conductorEvents(_ map: TempoMap, origin: Int, length: Int) -> [(tick: Int, bytes: [UInt8])] {
        let end = origin + max(1, length)
        var events: [(tick: Int, bytes: [UInt8])] = []
        for (index, point) in map.tempos.enumerated() {
            let next = index + 1 < map.tempos.count ? map.tempos[index + 1].tick : Int.max
            guard next > origin, point.tick < end else { continue }
            let start = max(origin, point.tick)
            guard map.slope(ofTempo: index) != 0 else {
                events.append((start - origin, tempoEvent(point.bpm)))
                continue
            }
            var tick = start
            // Over a length no song has, longer steps keep the file small.
            let step = max(rampStep, (min(next, end) - start) / 100_000)
            while tick < min(next, end) {
                let stepEnd = min(next, tick + step)
                // The step's average, so every step ends when it does in MyDAW.
                let seconds = map.seconds(atTick: stepEnd) - map.seconds(atTick: tick)
                events.append((tick - origin, tempoEvent(Double(stepEnd - tick) / Double(MIDITiming.ticksPerBeat) * 60 / seconds)))
                tick = stepEnd
            }
        }
        events.append((0, meterEvent(map.meter(atTick: origin))))
        for change in map.meters {
            let tick = map.bar(change.bar).startTick
            if tick > origin, tick < end { events.append((tick - origin, meterEvent(change.meter))) }
        }
        return events
    }

    private static func tempoEvent(_ bpm: Double) -> [UInt8] {
        let tempo = Int((60_000_000.0 / max(20.0, min(400.0, bpm))).rounded())
        return [0xFF, 0x51, 0x03, UInt8(tempo >> 16 & 0xFF), UInt8(tempo >> 8 & 0xFF), UInt8(tempo & 0xFF)]
    }

    /// The beat as a power of two, MIDI clocks per beat (24 to a quarter
    /// note), 32nd notes per quarter note.
    private static func meterEvent(_ meter: MusicalMeter) -> [UInt8] {
        [0xFF, 0x58, 0x04, UInt8(clamping: meter.beatsPerBar),
         UInt8(meter.beatUnit.trailingZeroBitCount), UInt8(clamping: 96 / meter.beatUnit), 8]
    }

    private static func chunk(_ track: OutputTrack, conductor: [(tick: Int, bytes: [UInt8])]) -> Data {
        var name = track.name
        while name.utf8.count > 120 { name.removeLast() }
        var bytes: [UInt8] = [0x00, 0xFF, 0x03] + variableLength(name.utf8.count) + Array(name.utf8)
        // Tempos and time signatures come first at their tick, then the
        // messages; at one tick and order they keep the order they were added
        // in (bank select before its program change).
        let messages = conductor.map { (tick: $0.tick, order: -1, bytes: $0.bytes) } + track.messages
        let order = messages.indices.sorted {
            let (a, b) = (messages[$0], messages[$1])
            return (a.tick, a.order, $0) < (b.tick, b.order, $1)
        }
        var last = 0
        for index in order {
            let message = messages[index]
            bytes += variableLength(message.tick - last) + message.bytes
            last = max(last, message.tick)
        }
        bytes += variableLength(track.endTick - last) + [0xFF, 0x2F, 0x00]
        let length = bytes.count
        return Data("MTrk".utf8) + Data([
            UInt8(length >> 24 & 0xFF), UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF),
        ]) + Data(bytes)
    }

    /// At most four bytes, as the format allows.
    private static func variableLength(_ value: Int) -> [UInt8] {
        var value = max(0, min(0x0FFF_FFFF, value))
        var bytes = [UInt8(value & 0x7F)]
        value >>= 7
        while value > 0 {
            bytes.insert(UInt8(value & 0x7F) | 0x80, at: 0)
            value >>= 7
        }
        return bytes
    }
}

private struct ByteReader {
    private let bytes: [UInt8]
    private var position: Int
    private let end: Int

    init(bytes: [UInt8]) {
        self.bytes = bytes
        position = 0
        end = bytes.count
    }

    private init(bytes: [UInt8], position: Int, end: Int) {
        self.bytes = bytes
        self.position = position
        self.end = end
    }

    var isAtEnd: Bool { position >= end }
    var count: Int { end - position }
    var remaining: ArraySlice<UInt8> { bytes[position..<end] }

    mutating func readByte() throws -> UInt8 {
        guard position < end else { throw StandardMIDIFile.ReadError.damaged }
        defer { position += 1 }
        return bytes[position]
    }

    mutating func readUInt16() throws -> UInt16 {
        UInt16(try readByte()) << 8 | UInt16(try readByte())
    }

    mutating func readUInt32() throws -> UInt32 {
        UInt32(try readUInt16()) << 16 | UInt32(try readUInt16())
    }

    mutating func readVariableLength() throws -> Int {
        var value = 0
        for _ in 0..<4 {
            let byte = try readByte()
            value = value << 7 | Int(byte & 0x7F)
            if byte & 0x80 == 0 { return value }
        }
        throw StandardMIDIFile.ReadError.damaged
    }

    /// The next four bytes as text, or nil at the end.
    mutating func readTag() -> String? {
        guard count >= 4 else { return nil }
        defer { position += 4 }
        return String(decoding: bytes[position..<position + 4], as: UTF8.self)
    }

    mutating func skip(_ length: Int) throws {
        guard length >= 0, length <= count else { throw StandardMIDIFile.ReadError.damaged }
        position += length
    }

    mutating func rewind(_ length: Int) {
        position = max(0, position - length)
    }

    /// The next `length` bytes as their own reader.
    mutating func slice(_ length: Int) throws -> ByteReader {
        guard length >= 0, length <= count else { throw StandardMIDIFile.ReadError.damaged }
        defer { position += length }
        return ByteReader(bytes: bytes, position: position, end: position + length)
    }
}
