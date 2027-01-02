import AppKit
import AudioToolbox

@_silgen_name("MyDAWARAOpenBridge")
private func araOpenBridge(_ type: UInt32, _ subtype: UInt32, _ manufacturer: UInt32) -> OpaquePointer?
@_silgen_name("MyDAWARACloseDocument") private func araCloseDocument(_ document: OpaquePointer) -> Int32
@_silgen_name("MyDAWARAIsBroken") private func araIsBroken(_ document: OpaquePointer) -> Int32
@_silgen_name("MyDAWARASetSong")
private func araSetSong(
    _ document: OpaquePointer, _ times: UnsafePointer<Double>, _ quarters: UnsafePointer<Double>, _ tempoCount: Int32,
    _ barQuarters: UnsafePointer<Double>, _ numerators: UnsafePointer<Int32>, _ denominators: UnsafePointer<Int32>, _ barCount: Int32)

/// An instrument with a timeline of its own that learns the song's tempos
/// from an ARA plug-in of the same maker.
struct ARATempoPair {
    let instrument: AudioComponentDescription
    let bridge: AudioComponentDescription
    /// The TCP port on this Mac the plug-in reaches the instrument through:
    /// one for all apps, held by the first that opens the plug-in.
    let port: UInt16

    static let all = [
        ARATempoPair(
            instrument: description("aumu", "SVS2", "Dtnc"), bridge: description("aumf", "SV2A", "Dtnc"), port: 40219),
    ]

    static func index(of instrument: AudioComponentDescription) -> Int? {
        all.firstIndex {
            $0.instrument.componentType == instrument.componentType
                && $0.instrument.componentSubType == instrument.componentSubType
                && $0.instrument.componentManufacturer == instrument.componentManufacturer
        }
    }

    /// The instrument's name as its maker gives it.
    var name: String {
        var description = instrument
        var name: Unmanaged<CFString>?
        guard let component = AudioComponentFindNext(nil, &description),
              AudioComponentCopyName(component, &name) == noErr, let name else { return "" }
        let full = name.takeRetainedValue() as String   // "maker: name"
        return full.components(separatedBy: ": ").dropFirst().first ?? full
    }

    var isPortFree: Bool {
        let handle = socket(AF_INET, SOCK_STREAM, 0)
        guard handle >= 0 else { return true }
        defer { close(handle) }
        // A connection of ours that has just ended does not count.
        var reuses: Int32 = 1
        setsockopt(handle, SOL_SOCKET, SO_REUSEADDR, &reuses, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        let isBound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(handle, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
        return isBound || errno != EADDRINUSE
    }

    private static func description(_ type: String, _ subtype: String, _ manufacturer: String) -> AudioComponentDescription {
        func code(_ text: String) -> OSType { text.utf8.reduce(0) { $0 << 8 | OSType($1) } }
        return AudioComponentDescription(
            componentType: code(type), componentSubType: code(subtype), componentManufacturer: code(manufacturer),
            componentFlags: 0, componentFlagsMask: 0)
    }
}

/// A message that stops nothing: work in MyDAW goes on beside it.
@MainActor
final class FloatingNotice: NSObject {
    private static var shown: [FloatingNotice] = []
    private let alert = NSAlert()

    static func show(_ title: String, _ text: String) {
        let notice = FloatingNotice()
        notice.alert.messageText = title
        notice.alert.informativeText = text
        let button = notice.alert.addButton(withTitle: String(localized: "OK"))
        button.target = notice
        button.action = #selector(close)
        notice.alert.layout()
        notice.alert.window.level = .floating
        notice.alert.window.center()
        notice.alert.window.orderFront(nil)
        shown.append(notice)
    }

    @objc private func close() {
        alert.window.orderOut(nil)
        Self.shown.removeAll { $0 === self }
    }
}

/// Keeps the instruments of `ARATempoPair` on the song's tempos and time
/// signatures: their ARA plug-in runs unseen and unheard as long as such an
/// instrument is there, and hands them on by itself. An instrument makes its
/// singing anew for every song it is sent, even the same one, which is heard
/// as a gap. So a song is sent only while nothing plays, and only when it or
/// the instruments changed.
@MainActor
final class ARATempoBridge {
    /// The song as it is now, and whether it is playing (or written to a file).
    private let song: () -> TempoMap
    private let isBusy: () -> Bool
    private let isOn: () -> Bool
    /// Another app holds the plug-in's port (the pair's name).
    var onPortTaken: ((String) -> Void)?

    private final class Link {
        /// Nil: the plug-in is missing or has failed; not tried again.
        var document: OpaquePointer?
        var instruments: Set<ObjectIdentifier> = []
        var sent: TempoMap?
        var sentAt = Date.distantPast
        /// Seconds until the instruments have the song sent last.
        var delay = 0.0
    }
    private var links: [Int: Link] = [:]
    private var instruments: [ObjectIdentifier: Int] = [:]
    /// When to look what there is to send; `isForced`: also the song sent last,
    /// which a new instrument has not heard.
    private var pending: Timer?
    private var pendingTimes: [(date: Date, isForced: Bool)] = []
    /// There is an instrument that has not been sent any song yet.
    private var hasNewInstrument = false
    /// Since when the port is taken, and whether that was told.
    private var portTaken: (since: Date, isTold: Bool)?
    /// A plug-in may let timers run while it is called: nothing of this
    /// begins anew meanwhile.
    private var isCalling = false

    /// An instrument connects to the plug-in some time after both are there.
    private static let connectionDelays = [0.5, 2.0]
    private static let changeDelay = 0.3
    /// How long a song takes to arrive, and the first one.
    private static let arrivalDelay = 0.4, firstArrivalDelay = 1.0
    private static let retryDelay = 0.3
    /// Another project may bring the next instrument in a moment.
    private static let closingDelay = 5.0

    init(song: @escaping () -> TempoMap, isBusy: @escaping () -> Bool, isOn: @escaping () -> Bool) {
        self.song = song
        self.isBusy = isBusy
        self.isOn = isOn
    }

    /// All instruments loaded now.
    func setInstruments(_ units: [(id: ObjectIdentifier, description: AudioComponentDescription)]) {
        var found: [ObjectIdentifier: Int] = [:]
        for unit in units { found[unit.id] = ARATempoPair.index(of: unit.description) }
        let old = instruments
        guard found != old else { return }
        instruments = found
        if found.keys.contains(where: { old[$0] == nil }) {
            scheduleConnection()
        } else {
            schedule(after: Self.closingDelay, isForced: false)
        }
    }

    /// Its settings were replaced, and with them the tempos it had.
    func instrumentRestored(_ id: ObjectIdentifier) {
        guard isOn(), instruments[id] != nil else { return }
        hasNewInstrument = true
        schedule(after: 0.05, isForced: true)
    }

    func songChanged() {
        guard !links.isEmpty else { return }
        // While a tempo is dragged, only its last value counts.
        pendingTimes.removeAll { !$0.isForced && $0.date.timeIntervalSinceNow <= Self.changeDelay }
        schedule(after: Self.changeDelay, isForced: false)
    }

    /// ARA was turned on or off in the settings.
    func settingChanged() {
        guard isOn() else {
            pending?.invalidate()
            pendingTimes = []
            guard !isCalling else { return schedule(after: Self.retryDelay, isForced: false) }   // closed then
            isCalling = true
            defer { isCalling = false }
            for index in Array(links.keys) { close(index) }
            return
        }
        if !instruments.isEmpty { scheduleConnection() }
    }

    /// Playback or an export is about to begin: what is still to be sent goes
    /// now, as nothing is sent until it ends. The seconds to wait for it.
    func sendBeforeStart() -> Double {
        guard isOn(), !instruments.isEmpty else { return 0 }
        let map = song()
        if hasNewInstrument || links.values.contains(where: { $0.document != nil && $0.sent != map }) {
            send(isForced: hasNewInstrument)
        }
        return links.values.reduce(0) { max($0, $1.sentAt.timeIntervalSinceNow + $1.delay) }
    }

    /// The plug-in is opened a moment later, not while the engine is being rebuilt.
    private func scheduleConnection() {
        hasNewInstrument = true
        schedule(after: 0.05, isForced: false)
        for delay in Self.connectionDelays { schedule(after: delay, isForced: true) }
    }

    private func openLinks() {
        for index in Set(instruments.values) where links[index] == nil {
            let pair = ARATempoPair.all[index], plugin = pair.bridge
            guard pair.isPortFree else {
                // Ours of a moment ago may still be closing: told a little later.
                let taken = portTaken ?? (Date(), false)
                portTaken = taken
                if !taken.isTold, taken.since.timeIntervalSinceNow < -1 {
                    portTaken?.isTold = true
                    onPortTaken?(pair.name)
                }
                continue
            }
            portTaken = nil
            let link = Link()
            link.document = ARAWatchdog.shared.during(pair.name) {
                araOpenBridge(plugin.componentType, plugin.componentSubType, plugin.componentManufacturer)
            }
            links[index] = link
        }
    }

    private func close(_ index: Int) {
        guard let link = links[index] else { return }
        // One that failed stays, so that it is not opened again.
        if let document = link.document {
            guard araIsBroken(document) == 0 else { return }
            let isClosed = ARAWatchdog.shared.during(ARATempoPair.all[index].name) { araCloseDocument(document) != 0 }
            guard isClosed else { return }
        }
        links[index] = nil
    }

    private func schedule(after delay: Double, isForced: Bool) {
        pendingTimes.append((Date(timeIntervalSinceNow: delay), isForced))
        setTimer()
    }

    private func setTimer(after delay: Double = 0) {
        pending?.invalidate()
        pending = nil
        guard let next = pendingTimes.map(\.date).min() else { return }
        let timer = Timer(fire: max(next, Date(timeIntervalSinceNow: delay)), interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.fire() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pending = timer
    }

    private func fire() {
        guard !isCalling else { return setTimer(after: Self.retryDelay) }
        let due = pendingTimes.filter { $0.date.timeIntervalSinceNow <= 0.01 }
        pendingTimes.removeAll { $0.date.timeIntervalSinceNow <= 0.01 }
        if !due.isEmpty, isOn() {
            let isForced = due.contains(where: \.isForced)
            if isBusy() {
                pendingTimes.append((Date(timeIntervalSinceNow: Self.retryDelay), isForced))
            } else {
                send(isForced: isForced)
            }
        } else if !due.isEmpty, !links.isEmpty {
            settingChanged()   // turned off while a plug-in was called
        }
        setTimer()
    }

    private func send(isForced: Bool) {
        guard !isCalling else { return }
        isCalling = true
        defer { isCalling = false }
        openLinks()
        let map = song()
        for (index, link) in links {
            let users = Set(instruments.filter { $0.value == index }.keys)
            guard !users.isEmpty else { close(index); continue }
            guard let document = link.document, isForced || map != link.sent else { continue }
            link.delay = hasNewInstrument ? Self.firstArrivalDelay : Self.arrivalDelay
            link.sent = map
            link.sentAt = Date()
            let line = map.araTimeline(stepsPerBeat: 4, limit: 1024)
            ARAWatchdog.shared.during(ARATempoPair.all[index].name) {
                araSetSong(
                    document, line.times, line.quarters, Int32(line.times.count),
                    line.barQuarters, line.numerators, line.denominators, Int32(line.barQuarters.count))
            }
        }
        // (The first look comes before the instrument listens.)
        if isForced { hasNewInstrument = false }
    }
}

/// A song as ARA describes it.
struct ARATimeline {
    /// Points the time runs straight between, in seconds and quarter notes.
    var times: [Double] = []
    var quarters: [Double] = []
    /// Where a time signature begins, in quarter notes.
    var barQuarters: [Double] = []
    var numerators: [Int32] = []
    var denominators: [Int32] = []
}

extension TempoMap {
    /// Gradual changes become `stepsPerBeat` points a beat, `limit` at most for each.
    func araTimeline(stepsPerBeat: Int, limit: Int) -> ARATimeline {
        let beat = MIDITiming.ticksPerBeat
        var ticks = Set(tempos.map { Double($0.tick) })
        for (point, next) in zip(tempos, tempos.dropFirst()) where point.isGradual {
            let steps = min(limit, max(1, (next.tick - point.tick) * stepsPerBeat / beat))
            for step in 1..<max(2, steps) { ticks.insert(Double(point.tick) + Double(next.tick - point.tick) * Double(step) / Double(steps)) }
        }
        ticks.insert(0)
        ticks.insert(Double((tempos.last?.tick ?? 0) + beat * 4))
        let sorted = ticks.sorted()
        return ARATimeline(
            times: sorted.map { seconds(atTick: $0) }, quarters: sorted.map { $0 / Double(beat) },
            barQuarters: meters.map { Double(bar($0.bar).startTick) / Double(beat) },
            numerators: meters.map { Int32($0.meter.beatsPerBar) }, denominators: meters.map { Int32($0.meter.beatUnit) })
    }
}
