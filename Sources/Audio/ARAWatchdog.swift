import AppKit

@_silgen_name("MyDAWARAIsInCall") private func araIsInCall() -> Int32

/// Notices when the main thread does not come back from an ARA plug-in, which
/// nothing in MyDAW could then tell the user, and offers to wait or to start
/// again without ARA. The project is brought back as after any abnormal end.
final class ARAWatchdog: @unchecked Sendable {
    static let shared = ARAWatchdog()

    enum Answer { case none, wait, restart }

    /// Seconds the main thread may be away.
    var patience = 10.0
    /// Shows the question until it is answered or `isOver`, on the watching thread.
    var ask: (_ plugin: String, _ isOver: () -> Bool) -> Answer = ARAWatchdog.ask
    var restart: () -> Void = ARAWatchdog.restartWithoutARA

    private let lock = NSLock()
    private var lastBeat = 0.0
    private var plugin = ""
    private var isWatching = false
    private var generation = 0
    private var timer: Timer?

    /// Time the Mac sleeps does not count.
    private static var now: Double { ProcessInfo.processInfo.systemUptime }

    @MainActor
    func start(watching plugin: String) {
        beat()
        let (wasWatching, generation) = lock.withLock {
            self.plugin = plugin
            defer { isWatching = true }
            if !isWatching { self.generation += 1 }
            return (isWatching, self.generation)
        }
        guard !wasWatching else { return }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.beat() }
        // Common modes: also in menus, drags and the progress window.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        let thread = Thread { [self] in watch(generation) }
        thread.name = "MyDAW ARA watchdog"
        thread.start()
    }

    @MainActor
    func stop() {
        timer?.invalidate()
        timer = nil
        lock.withLock { isWatching = false }
    }

    /// Watches one call to a plug-in, beside one that is watched all the time.
    @MainActor
    func during<Result>(_ plugin: String, _ call: () -> Result) -> Result {
        let watched = lock.withLock { isWatching ? self.plugin : nil }
        start(watching: plugin)
        defer { if let watched { start(watching: watched) } else { stop() } }
        return call()
    }

    private func beat() { lock.withLock { lastBeat = Self.now } }

    private func watch(_ generation: Int) {
        /// After "Wait": asked again only after this much longer.
        var allowed = patience
        while let (beat, plugin) = lock.withLock({ isWatching && self.generation == generation ? (lastBeat, self.plugin) : nil }) {
            usleep(250_000)
            guard Self.now - beat > patience else { allowed = patience; continue }
            // MyDAW's own long work is not the plug-in's doing.
            guard Self.now - beat > allowed, araIsInCall() != 0 || isEditorOpen else { continue }
            let answer = ask(plugin) { [self] in lock.withLock { lastBeat } != beat }
            if answer == .restart { return restart() }
            allowed = Self.now - beat + patience * 3
        }
    }

    /// Set by the editor: its window's own event handling can hang as well.
    private var isEditorOpen: Bool { lock.withLock { editorIsOpen } }
    private var editorIsOpen = false
    func noteEditor(isOpen: Bool) { lock.withLock { editorIsOpen = isOpen } }

    // MARK: Without the main thread

    private static func ask(_ plugin: String, isOver: () -> Bool) -> Answer {
        let texts: [CFString: Any] = [
            kCFUserNotificationAlertHeaderKey: String(localized: "MyDAW is waiting for \(plugin), which does not respond."),
            kCFUserNotificationAlertMessageKey: String(localized: "You can wait, or restart MyDAW with ARA turned off. After a restart, MyDAW offers the project as it was last autosaved or saved. Changes made since then are lost. ARA can be turned on again in the settings."),
            kCFUserNotificationDefaultButtonTitleKey: String(localized: "Wait"),
            kCFUserNotificationAlternateButtonTitleKey: String(localized: "Restart with ARA Off"),
        ]
        var error: Int32 = 0
        guard let alert = CFUserNotificationCreate(nil, 0, kCFUserNotificationCautionAlertLevel, &error, texts as CFDictionary), error == 0 else { return .none }
        var flags: CFOptionFlags = 0
        while CFUserNotificationReceiveResponse(alert, 0.5, &flags) != 0 {
            if isOver() {
                CFUserNotificationCancel(alert)
                return .none
            }
        }
        return flags & 3 == kCFUserNotificationAlternateResponse ? .restart : .wait
    }

    private static func restartWithoutARA() {
        UserDefaults.standard.set(false, forKey: ARAClipHost.isOnKey)
        UserDefaults.standard.synchronize()
        // Opened once this process is gone, which the new one takes for an
        // abnormal end: it then offers the autosave.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c", "while /bin/kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open -n \"$2\"", "sh",
            String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundleURL.path,
        ]
        try? process.run()
        _exit(1)
    }
}
