import AppKit
import Foundation

/// What MyDAW notes on disk while a project is open and takes away when it
/// quits normally. One that is left without its process tells the next launch
/// that MyDAW ended abnormally: a crash, a forced quit or a power failure.
struct SessionRecord: Codable {
    enum Activity: String, Codable {
        case opening, stopped, playing, recording
    }

    var processID: Int32
    /// Tells the process from a later one that was given the same ID.
    var processStart: Double
    var projectPath: String
    var openedAt: Date
    var activity: Activity
    /// The autosave the project was opened with.
    var recoveredFrom: String?

    var projectURL: URL { URL(fileURLWithPath: projectPath) }
    var projectName: String { projectURL.deletingPathExtension().lastPathComponent }
}

/// Keeps this process's record, in a file of its own: when MyDAW relaunches
/// itself, two processes run for a moment.
@MainActor
final class SessionLog {
    private(set) var record: SessionRecord?
    private let folder: URL
    private let processID = ProcessInfo.processInfo.processIdentifier

    init(folder: URL = SessionLog.defaultFolder) {
        self.folder = folder
    }

    nonisolated static var defaultFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MyDAW/Sessions", isDirectory: true)
    }

    private var fileURL: URL { folder.appendingPathComponent("\(processID).json") }

    func begin(projectURL: URL, activity: SessionRecord.Activity, recoveredFrom: URL? = nil) {
        record = SessionRecord(
            processID: processID,
            processStart: Self.startTime(of: processID) ?? 0,
            projectPath: projectURL.standardizedFileURL.path,
            openedAt: Date(),
            activity: activity,
            recoveredFrom: recoveredFrom?.standardizedFileURL.path
        )
        write()
    }

    func setActivity(_ activity: SessionRecord.Activity) {
        guard record != nil, record?.activity != activity else { return }
        record?.activity = activity
        write()
    }

    /// Save As continues the session under the new name.
    func setProject(_ url: URL) {
        let path = url.standardizedFileURL.path
        guard record != nil, record?.projectPath != path else { return }
        record?.projectPath = path
        write()
    }

    /// The normal end: nothing to report at the next launch.
    func end() {
        record = nil
        try? FileManager.default.removeItem(at: fileURL)
    }

    private func write() {
        guard let record else { return }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(record).write(to: fileURL, options: .atomic)
        } catch {
            print("[Session] not recorded: \(error.localizedDescription)")
        }
    }

    // MARK: Records left behind

    /// The newest record whose process has gone.
    func abandonedRecord() -> SessionRecord? {
        abandoned().map(\.record).max { $0.openedAt < $1.openedAt }
    }

    /// Once the user has answered the report.
    func removeAbandoned() {
        for (url, _) in abandoned() { try? FileManager.default.removeItem(at: url) }
    }

    private func abandoned() -> [(url: URL, record: SessionRecord)] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { url in
            guard url.pathExtension == "json",
                  let data = try? Data(contentsOf: url),
                  let record = try? JSONDecoder().decode(SessionRecord.self, from: data),
                  !Self.isRunning(record.processID, startedAt: record.processStart) else { return nil }
            return (url, record)
        }
    }

    nonisolated static func isRunning(_ processID: Int32, startedAt start: Double) -> Bool {
        startTime(of: processID).map { abs($0 - start) < 0.001 } ?? false
    }

    /// When a process started, in seconds since 1970; nil if there is none.
    nonisolated static func startTime(of processID: Int32) -> Double? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, processID]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == processID else { return nil }
        let start = info.kp_proc.p_starttime
        return Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000
    }
}

/// What can be done after an abnormal end, found from the record and the files.
struct RecoveryPlan {
    let record: SessionRecord
    /// The newest readable autosave of that session, if any.
    let autosave: (url: URL, date: Date)?
    /// Newer autosaves that could not be read.
    let hasUnreadableAutosave: Bool
    /// When the project file was last saved; nil when it is gone.
    let savedAt: Date?
    /// Recordings made since then that no clip uses.
    let unusedRecordings: [String]
    let crashReport: URL?

    enum Choice { case restore, openSaved, dontOpen }

    /// MyDAW ended again while it opened a restored project.
    var failedWhileRestoring: Bool { record.activity == .opening && record.recoveredFrom != nil }

    var choices: [Choice] {
        (autosave == nil ? [] : [.restore]) + (savedAt == nil ? [] : [.openSaved]) + [.dontOpen]
    }

    var defaultChoice: Choice {
        if failedWhileRestoring { return .dontOpen }
        guard let autosave else { return savedAt == nil ? .dontOpen : .openSaved }
        // File names hold whole seconds: one of the same second is not older.
        if let savedAt, savedAt >= autosave.date.addingTimeInterval(1.0) { return .openSaved }
        return .restore
    }

    init(record: SessionRecord, crashReportsFolder: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports")) {
        self.record = record
        let projectURL = record.projectURL
        let folder = projectURL.deletingLastPathComponent()

        // Older autosaves belong to work the user has since saved or dropped,
        // except the one this session was opened with.
        var found: (url: URL, date: Date)?
        var foundDocument: ProjectDocument?
        var sawUnreadable = false
        let files = (try? AutosaveFiles.files(projectName: record.projectName, in: folder)) ?? []
        for url in files.reversed() {
            guard let date = AutosaveFiles.source(of: url)?.date,
                  date >= record.openedAt.addingTimeInterval(-1.0)
                    || url.standardizedFileURL.path == record.recoveredFrom else { continue }
            if let document = Self.document(at: url) {
                found = (url, date)
                foundDocument = document
                break
            }
            sawUnreadable = true
        }
        autosave = found
        hasUnreadableAutosave = sawUnreadable
        savedAt = (try? projectURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate

        let since = found?.date ?? record.openedAt
        let documents = [foundDocument, Self.document(at: projectURL)].compactMap { $0 }
        let usedNames = Set(documents.flatMap { $0.tracks.flatMap { $0.clips.flatMap { [$0.filePath] + ($0.tempo?.recordingPaths ?? []) }.map { Self.name(ofPath: $0) } } })
        let recordings = (try? FileManager.default.contentsOfDirectory(
            at: folder.appendingPathComponent("Recordings", isDirectory: true),
            includingPropertiesForKeys: [.creationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        unusedRecordings = recordings.filter { url in
            guard url.pathExtension.lowercased() == "wav",
                  let made = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate else { return false }
            return made >= since && !usedNames.contains(Self.name(ofPath: url.path))
        }
        .map(\.lastPathComponent)
        .sorted { $0.localizedStandardCompare($1) == .orderedAscending }

        let reports = (try? FileManager.default.contentsOfDirectory(
            at: crashReportsFolder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        crashReport = reports.compactMap { url -> (URL, Date)? in
            guard url.lastPathComponent.hasPrefix("MyDAW-"), url.pathExtension == "ips",
                  let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                  date >= record.openedAt else { return nil }
            return (url, date)
        }
        .max { $0.1 < $1.1 }?.0
    }

    private static func document(at url: URL) -> ProjectDocument? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(ProjectDocument.self, from: $0) }
    }

    private static func name(ofPath path: String) -> String {
        (path as NSString).lastPathComponent.precomposedStringWithCanonicalMapping
    }
}

/// The report shown at the launch after an abnormal end.
@MainActor
enum RecoveryReport {
    static func alert(for plan: RecoveryPlan) -> (alert: NSAlert, buttons: [RecoveryPlan.Choice]) {
        let alert = NSAlert()
        // MyDAW can quit without an answer; the report then comes again.
        alert.window.preventsApplicationTerminationWhenModal = false
        alert.alertStyle = .warning
        alert.messageText = String(localized: "MyDAW did not quit normally last time.")

        var lines = [
            String(localized: "Project: \(plan.record.projectName)"),
            plan.record.projectURL.deletingLastPathComponent().path,
            String(localized: "At that time: \(activityText(plan))"),
            String(localized: "Last autosave: \(text(plan.autosave?.date))"),
            String(localized: "Last manual save: \(text(plan.savedAt))"),
            "",
        ]
        if plan.failedWhileRestoring {
            lines.append(String(localized: "It ended again while restoring. A plug-in in the project may be the cause."))
        } else if plan.defaultChoice == .restore {
            lines.append(String(localized: "The newest autosave can be restored. The project file does not change until you save."))
        } else if plan.autosave != nil {
            lines.append(String(localized: "The manual save is newer than the autosave."))
        } else if plan.savedAt != nil {
            lines.append(String(localized: "There is no autosave from that time."))
        } else {
            lines.append(String(localized: "The project file could not be found."))
        }
        if plan.hasUnreadableAutosave {
            lines.append(String(localized: "A newer autosave could not be read."))
        }
        alert.informativeText = lines.joined(separator: "\n")
        alert.accessoryView = accessoryView(for: plan)

        // The first button is the default one (Return).
        let buttons = [plan.defaultChoice] + plan.choices.filter { $0 != plan.defaultChoice }
        for choice in buttons {
            let button: NSButton
            switch choice {
            case .restore: button = alert.addButton(withTitle: String(localized: "Restore: Open Last Autosave"))
            case .openSaved: button = alert.addButton(withTitle: String(localized: "Open Last Manual Save"))
            case .dontOpen: button = alert.addButton(withTitle: String(localized: "Don't Open"))
            }
            if choice == .dontOpen, choice != plan.defaultChoice { button.keyEquivalent = "\u{1b}" }
        }
        return (alert, buttons)
    }

    private static func activityText(_ plan: RecoveryPlan) -> String {
        switch plan.record.activity {
        case .opening: return String(localized: "opening the project")
        case .stopped: return String(localized: "stopped")
        case .playing: return String(localized: "playing")
        case .recording: return String(localized: "recording")
        }
    }

    private static func text(_ date: Date?) -> String {
        date?.formatted(date: .long, time: .standard) ?? String(localized: "none")
    }

    private static func accessoryView(for plan: RecoveryPlan) -> NSView? {
        var views: [NSView] = []
        if !plan.unusedRecordings.isEmpty {
            let label = NSTextField(wrappingLabelWithString: String(localized: "Recordings not used by any clip (in the Recordings folder; they can be imported):"))
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            label.widthAnchor.constraint(equalToConstant: 320).isActive = true
            label.preferredMaxLayoutWidth = 320
            let shown = plan.unusedRecordings.prefix(8)
            var names = shown.joined(separator: "\n")
            if plan.unusedRecordings.count > shown.count {
                names += "\n" + String(localized: "and \(plan.unusedRecordings.count - shown.count) more")
            }
            let list = NSTextField(wrappingLabelWithString: names)
            list.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            list.preferredMaxLayoutWidth = 320
            views += [label, list]
        }
        if let report = plan.crashReport {
            views.append(CrashReportButton(report: report))
        }
        guard !views.isEmpty else { return nil }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.frame.size = stack.fittingSize
        return stack
    }

    private final class CrashReportButton: NSButton {
        private var report: URL?

        convenience init(report: URL) {
            self.init(title: String(localized: "Show Crash Report in Finder"), target: nil, action: nil)
            bezelStyle = .rounded
            controlSize = .small
            self.report = report
            target = self
            action = #selector(show)
        }

        @objc private func show() {
            if let report { NSWorkspace.shared.activateFileViewerSelecting([report]) }
        }
    }
}
