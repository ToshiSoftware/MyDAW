import AppKit

/// A message as it came in, taken on the CoreMIDI thread.
struct MIDIMonitorMessage: Sendable {
    let hostTime: UInt64
    let portName: String
    /// The bytes; of a long System Exclusive message the first ones.
    let bytes: [UInt8]
    let byteCount: Int
}

/// Takes the incoming messages for the MIDI monitor, only while it is open.
/// Written on the CoreMIDI thread, emptied on the main thread.
final class MIDIMonitorFeed: @unchecked Sendable {
    /// Messages kept between two looks, against a flood.
    private static let capacity = 4_000
    private static let sysExBytesKept = 64

    private let lock = NSLock()
    private var isActive = false
    private var takesClock = false
    private var portNames: [ObjectIdentifier: String] = [:]
    private var messages: [MIDIMonitorMessage] = []
    /// System Exclusive messages coming in pieces, by source.
    private var sysEx: [ObjectIdentifier: (bytes: [UInt8], count: Int)] = [:]

    func setActive(_ active: Bool) {
        lock.withLock {
            isActive = active
            messages = []
            sysEx = [:]
        }
    }

    /// Clock and active sensing come many times a second, so they are taken
    /// only when shown.
    func setTakesClock(_ takes: Bool) {
        lock.withLock { takesClock = takes }
    }

    func setPortName(_ name: String, of source: MIDIMessageCounter) {
        lock.withLock { portNames[ObjectIdentifier(source)] = name }
    }

    func takeMessages() -> [MIDIMonitorMessage] {
        lock.withLock {
            defer { messages = [] }
            return messages
        }
    }

    /// One universal MIDI packet of a MIDI 1.0 source: `type` 1 (system), 2
    /// (channel) or 3 (a piece of a System Exclusive message).
    func receive(type: Int, word: UInt32, nextWord: UInt32, source: MIDIMessageCounter?, hostTime: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard isActive else { return }
        let key = source.map { ObjectIdentifier($0) }
        let status = UInt8(word >> 16 & 0xFF)
        let data = [UInt8(word >> 8 & 0x7F), UInt8(word & 0x7F)]
        switch type {
        case 1:
            if status == 0xF8 || status == 0xFE, !takesClock { return }
            // Song position has two data bytes, time code and song select one.
            let length = status == 0xF2 ? 2 : (status == 0xF1 || status == 0xF3 ? 1 : 0)
            append([status] + data.prefix(length), key, hostTime)
        case 2:
            let kind = status & 0xF0
            append([status] + data.prefix(kind == 0xC0 || kind == 0xD0 ? 1 : 2), key, hostTime)
        case 3:
            guard let key else { return }
            // 0: whole message, 1: its start, 2: more of it, 3: its end.
            let piece = word >> 20 & 0xF
            let count = min(6, Int(word >> 16 & 0xF))
            let bytes = (data + [24, 16, 8, 0].map { UInt8(nextWord >> $0 & 0x7F) }).prefix(count)
            if piece == 0 || piece == 1 { sysEx[key] = ([0xF0], 1) }
            // The monitor opened, or resumed, in the middle of a message.
            guard var message = sysEx[key] else { return }
            message.bytes += bytes.prefix(max(0, Self.sysExBytesKept - message.bytes.count))
            message.count += count
            guard piece == 0 || piece == 3 else {
                sysEx[key] = message
                return
            }
            sysEx[key] = nil
            if message.bytes.count == message.count { message.bytes.append(0xF7) }
            append(message.bytes, key, hostTime, count: message.count + 1)
        default:
            break
        }
    }

    /// Call with the lock held.
    private func append(_ bytes: [UInt8], _ source: ObjectIdentifier?, _ hostTime: UInt64, count: Int? = nil) {
        guard messages.count < Self.capacity else { return }
        messages.append(MIDIMonitorMessage(hostTime: hostTime, portName: source.flatMap { portNames[$0] } ?? "?",
                                           bytes: bytes, byteCount: count ?? bytes.count))
    }
}

/// One line of the monitor.
struct MIDIMonitorLine {
    enum Group: Int, CaseIterable {
        case notes, controls, system, clock
    }

    let group: Group
    let time: String
    let port: String
    let channel: String
    let kind: String
    let value: String
    let data: String

    var text: String { [time, port, channel, kind, value, data].joined(separator: "\t") }

    @MainActor
    init(_ message: MIDIMonitorMessage, time: String) {
        self.time = time
        port = message.portName
        let hex = message.bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
        data = message.byteCount > message.bytes.count ? hex + " …" : hex
        let status = message.bytes.first ?? 0
        let data1 = message.bytes.count > 1 ? Int(message.bytes[1]) : 0
        let data2 = message.bytes.count > 2 ? Int(message.bytes[2]) : 0
        guard status < 0xF0 else {
            channel = ""
            group = status == 0xF8 || status == 0xFE ? .clock : .system
            switch status {
            case 0xF0:
                kind = String(localized: "System Exclusive")
                value = String(localized: "\(message.byteCount) bytes")
            case 0xF1: kind = String(localized: "MIDI Time Code"); value = "\(data1)"
            case 0xF2: kind = String(localized: "Song Position"); value = "\(data2 << 7 | data1)"
            case 0xF3: kind = String(localized: "Song Select"); value = "\(data1)"
            case 0xF6: kind = String(localized: "Tune Request"); value = ""
            case 0xF8: kind = String(localized: "MIDI Clock"); value = ""
            case 0xFA: kind = String(localized: "MIDI Start"); value = ""
            case 0xFB: kind = String(localized: "MIDI Continue"); value = ""
            case 0xFC: kind = String(localized: "MIDI Stop"); value = ""
            case 0xFE: kind = String(localized: "Active Sensing"); value = ""
            case 0xFF: kind = String(localized: "System Reset"); value = ""
            default: kind = String(format: "%02X", status); value = ""
            }
            return
        }
        channel = "\(status & 0x0F + 1)"
        let note = "\(PianoRollCanvas.noteName(data1)) (\(data1))"
        switch status & 0xF0 {
        case 0x80:
            group = .notes
            kind = String(localized: "Note Off")
            value = note
        case 0x90:
            group = .notes
            // Many keyboards send velocity 0 for a note off.
            kind = data2 > 0 ? String(localized: "Note On") : String(localized: "Note Off")
            value = data2 > 0 ? note + "  " + String(localized: "Velocity \(data2)") : note
        case 0xA0:
            group = .controls
            kind = String(localized: "Poly Aftertouch")
            value = "\(note)  \(data2)"
        case 0xB0:
            group = .controls
            kind = String(localized: "Control Change")
            let lane = PianoRollController.Lane.control(UInt8(data1))
            let number = lane.controlNumberText ?? ""
            value = PianoRollController.Lane.all.contains(lane) ? "\(number) \(lane.title)  \(data2)" : "\(number)  \(data2)"
        case 0xC0:
            group = .controls
            kind = String(localized: "Program Change")
            value = "\(data1)"
        case 0xD0:
            group = .controls
            kind = String(localized: "Aftertouch")
            value = "\(data1)"
        default:
            group = .controls
            kind = String(localized: "Pitch Bend")
            let bend = (data2 << 7 | data1) - 8192
            value = bend > 0 ? "+\(bend)" : "\(bend)"
        }
    }
}

/// The MIDI monitor: a window listing every message that comes in from the
/// MIDI sources, whatever track is armed. Opened from the status bar's MIDI
/// item or the Window menu.
@MainActor
final class MIDIMonitorHost: NSObject, NSWindowDelegate {
    private static let windowAutosaveName = "MyDAWMIDIMonitorWindow"
    nonisolated let feed = MIDIMonitorFeed()
    private var window: NSWindow?
    private var view: MIDIMonitorView?
    private var timer: Timer?
    private let secondsPerHostTick: Double
    private let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    override init() {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        secondsPerHostTick = Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000.0
        super.init()
    }

    func toggle() {
        if window?.isVisible == true { hide() } else { show() }
    }

    func show() {
        let view = makeWindowIfNeeded()
        feed.setTakesClock(view.shows(.clock))
        feed.setActive(!view.isPaused)
        // The main window stays key: the monitor is only looked at.
        window?.orderFront(nil)
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            onMainThread { self?.tick() }
        }
        // .common: goes on while a menu is open.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func hide() {
        stop()
        window?.orderOut(nil)
    }

    func windowWillClose(_ notification: Notification) {
        stop()
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
        feed.setActive(false)
    }

    private func tick() {
        let messages = feed.takeMessages()
        guard !messages.isEmpty, let view else { return }
        let now = mach_absolute_time()
        let date = Date()
        view.append(messages.map { message in
            // When it was played, by the device's time stamp.
            let age = Double(Int64(bitPattern: now &- message.hostTime)) * secondsPerHostTick
            return MIDIMonitorLine(message, time: timeFormatter.string(from: date.addingTimeInterval(-age)))
        })
    }

    private func makeWindowIfNeeded() -> MIDIMonitorView {
        if let view { return view }
        let view = MIDIMonitorView(frame: NSRect(x: 0, y: 0, width: 880, height: 400))
        view.onPause = { [weak self] paused in self?.feed.setActive(!paused) }
        view.onShowsClock = { [weak self] shows in self?.feed.setTakesClock(shows) }
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.title = String(localized: "MIDI Monitor")
        window.contentView = view
        window.contentMinSize = NSSize(width: 560, height: 200)
        window.isReleasedWhenClosed = false
        window.delegate = self
        // As plug-in windows: Space runs the transport, above the main
        // window, visible while MyDAW is in the background.
        window.identifier = AudioEngineManager.pluginWindowIdentifier
        window.level = NSApp.isActive ? .floating : .normal
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.center()
        window.setFrameAutosaveName(Self.windowAutosaveName)
        self.window = window
        self.view = view
        return view
    }
}

/// The monitor's window: what to show and Pause / Clear / Copy on top, the
/// list under them, the newest message last.
final class MIDIMonitorView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    /// Lines kept.
    private static let capacity = 2_000
    private static let columns: [(id: String, width: CGFloat)] = [
        ("time", 88), ("port", 130), ("channel", 28), ("kind", 155), ("value", 205), ("data", 130),
    ]

    var onPause: ((Bool) -> Void)?
    var onShowsClock: ((Bool) -> Void)?
    private(set) var isPaused = false
    private var lines: [MIDIMonitorLine] = []
    /// The lines of the groups shown.
    private(set) var shownLines: [MIDIMonitorLine] = []
    private var checkboxes: [MIDIMonitorLine.Group: NSButton] = [:]
    private let table = MIDIMonitorTable()
    private let scrollView = NSScrollView()
    private let pauseButton = NSButton()

    override init(frame: NSRect) {
        super.init(frame: frame)
        let bar = NSStackView()
        bar.orientation = .horizontal
        bar.spacing = 12
        for group in MIDIMonitorLine.Group.allCases {
            let title: String
            switch group {
            case .notes: title = String(localized: "Notes")
            case .controls: title = String(localized: "Controls")
            case .system: title = String(localized: "System")
            case .clock: title = String(localized: "Clock / Active Sensing")
            }
            let box = NSButton(checkboxWithTitle: title, target: self, action: #selector(groupsChanged))
            box.state = group == .clock ? .off : .on
            checkboxes[group] = box
            bar.addArrangedSubview(box)
        }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        bar.addArrangedSubview(spacer)
        pauseButton.title = String(localized: "Pause")
        pauseButton.setButtonType(.pushOnPushOff)
        pauseButton.bezelStyle = .rounded
        pauseButton.target = self
        pauseButton.action = #selector(pauseChanged)
        let clear = NSButton(title: String(localized: "Clear"), target: self, action: #selector(clearLines))
        let copy = NSButton(title: String(localized: "Copy"), target: self, action: #selector(copyLines))
        copy.toolTip = String(localized: "Copies the selected lines, or all of them")
        [pauseButton, clear, copy].forEach(bar.addArrangedSubview)
        // Space stays with the transport.
        for case let button as NSButton in bar.arrangedSubviews { button.refusesFirstResponder = true }

        let titles = [
            "time": String(localized: "Time"), "port": String(localized: "Device"), "channel": "Ch",
            "kind": String(localized: "Message"), "value": String(localized: "Value"), "data": String(localized: "Data"),
        ]
        for column in Self.columns {
            let tableColumn = NSTableColumn(identifier: .init(column.id))
            tableColumn.title = titles[column.id] ?? ""
            tableColumn.width = column.width
            tableColumn.minWidth = 30
            table.addTableColumn(tableColumn)
        }
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 17
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.onCopy = { [weak self] in self?.copyLines() }
        scrollView.documentView = table
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .noBorder

        for view in [bar, scrollView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            bar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            scrollView.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 8),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func shows(_ group: MIDIMonitorLine.Group) -> Bool { checkboxes[group]?.state == .on }

    func append(_ newLines: [MIDIMonitorLine]) {
        lines += newLines
        // The rows move only when old ones go, so a selection is dropped then.
        let isTrimmed = lines.count > Self.capacity
        if isTrimmed { lines.removeFirst(lines.count - Self.capacity) }
        reload(keepsSelection: !isTrimmed)
    }

    private func reload(keepsSelection: Bool) {
        // Follows the newest line unless scrolled up to read.
        let visible = scrollView.documentVisibleRect
        let isAtEnd = visible.maxY >= table.bounds.maxY - table.rowHeight
        let selection = keepsSelection ? table.selectedRowIndexes : []
        shownLines = lines.filter { shows($0.group) }
        table.reloadData()
        table.selectRowIndexes(selection, byExtendingSelection: false)
        if isAtEnd, !shownLines.isEmpty { table.scrollRowToVisible(shownLines.count - 1) }
    }

    @objc private func groupsChanged() {
        onShowsClock?(shows(.clock))
        reload(keepsSelection: false)
    }

    @objc private func pauseChanged() {
        isPaused = pauseButton.state == .on
        onPause?(isPaused)
    }

    @objc private func clearLines() {
        lines = []
        reload(keepsSelection: false)
    }

    @objc private func copyLines() {
        let selected = table.selectedRowIndexes.filter { shownLines.indices.contains($0) }
        let copied = selected.isEmpty ? shownLines : selected.map { shownLines[$0] }
        guard !copied.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(copied.map(\.text).joined(separator: "\n"), forType: .string)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { shownLines.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier, shownLines.indices.contains(row) else { return nil }
        let label = tableView.makeView(withIdentifier: id, owner: nil) as? NSTextField ?? {
            let label = NSTextField(labelWithString: "")
            label.identifier = id
            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            label.lineBreakMode = .byTruncatingTail
            return label
        }()
        let line = shownLines[row]
        switch id.rawValue {
        case "time": label.stringValue = line.time
        case "port": label.stringValue = line.port
        case "channel": label.stringValue = line.channel
        case "kind": label.stringValue = line.kind
        case "value": label.stringValue = line.value
        default: label.stringValue = line.data
        }
        return label
    }
}

/// ⌘C copies the selected lines.
private final class MIDIMonitorTable: NSTableView {
    var onCopy: (() -> Void)?

    @objc func copy(_ sender: Any?) {
        onCopy?()
    }
}
