import AppKit
import Foundation

/// The autosave settings: MyDAW's own, not the project's.
enum AutosaveSettings {
    static let intervalRange = 1...60
    static let fileCountRange = 5...99
    private static let intervalKey = "MyDAW.autosaveIntervalMinutes"
    private static let fileCountKey = "MyDAW.autosaveFileCount"

    static var intervalMinutes: Int {
        get { value(forKey: intervalKey, default: 5, in: intervalRange) }
        set { UserDefaults.standard.set(clamp(newValue, to: intervalRange), forKey: intervalKey) }
    }

    /// Files kept for each project.
    static var fileCount: Int {
        get { value(forKey: fileCountKey, default: 20, in: fileCountRange) }
        set { UserDefaults.standard.set(clamp(newValue, to: fileCountRange), forKey: fileCountKey) }
    }

    private static func value(forKey key: String, default standard: Int, in range: ClosedRange<Int>) -> Int {
        clamp(UserDefaults.standard.object(forKey: key) as? Int ?? standard, to: range)
    }

    private static func clamp(_ value: Int, to range: ClosedRange<Int>) -> Int {
        min(range.upperBound, max(range.lowerBound, value))
    }
}

/// The files in a project folder's "autosave" folder, named
/// "autosave_<project name>_<YYYY_MM_DD_HH_MM_SS>.mydaw".
enum AutosaveFiles {
    static let folderName = "autosave"
    private static let prefix = "autosave_"
    private static let suffix = ".mydaw"
    /// A file name holds up to 255 bytes; this leaves room for the rest.
    private static let maximumNameBytes = 200

    static func folder(in projectFolder: URL) -> URL {
        projectFolder.appendingPathComponent(folderName, isDirectory: true)
    }

    static func fileName(projectName: String, date: Date) -> String {
        stem(projectName) + timestampFormatter.string(from: date) + suffix
    }

    /// The project's autosaves, oldest first. Only names of exactly this form
    /// count: projects sharing the folder ("Song", "Song_2") and any other
    /// file there are left alone.
    static func files(projectName: String, in projectFolder: URL) throws -> [URL] {
        let stem = stem(projectName)
        return try FileManager.default.contentsOfDirectory(
            at: folder(in: projectFolder),
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        .compactMap { url -> (url: URL, timestamp: String)? in
            let name = url.lastPathComponent.precomposedStringWithCanonicalMapping
            guard name.hasPrefix(stem), name.hasSuffix(suffix),
                  name.count > stem.count + suffix.count else { return nil }
            let timestamp = String(name.dropFirst(stem.count).dropLast(suffix.count))
            return isTimestamp(timestamp) ? (url, timestamp) : nil
        }
        .sorted { $0.timestamp < $1.timestamp }
        .map(\.url)
    }

    /// Writes a new autosave, then deletes the oldest past `keeping`.
    @discardableResult
    static func write(_ data: Data, projectName: String, in projectFolder: URL, date: Date = Date(), keeping count: Int) throws -> URL {
        let folder = folder(in: projectFolder)
        // Not with intermediate folders: when the project's folder or disk is
        // gone, it must not be made anew.
        var isDirectory: ObjCBool = false
        if !FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory) || !isDirectory.boolValue {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        let url = folder.appendingPathComponent(fileName(projectName: projectName, date: date))
        try data.write(to: url, options: .atomic)
        // The new file is safe: failing to tidy up is no failed save.
        let existing = (try? files(projectName: projectName, in: projectFolder)) ?? []
        for old in existing.dropLast(count) where old.lastPathComponent != url.lastPathComponent {
            try? FileManager.default.removeItem(at: old)
        }
        return url
    }

    /// The project an autosave was made from, and when; nil for any other
    /// file, also one that only has such a name.
    static func source(of url: URL) -> (projectURL: URL, date: Date)? {
        let folder = url.standardizedFileURL.deletingLastPathComponent()
        let name = url.lastPathComponent.precomposedStringWithCanonicalMapping
        guard folder.lastPathComponent == folderName,
              name.hasPrefix(prefix), name.hasSuffix(suffix) else { return nil }
        let middle = name.dropFirst(prefix.count).dropLast(suffix.count)
        let timestamp = String(middle.suffix(timestampLength))
        var projectName = String(middle.dropLast(timestampLength + 1))
        guard !projectName.isEmpty, isTimestamp(timestamp),
              middle.dropLast(timestampLength).hasSuffix("_"),
              let date = timestampFormatter.date(from: timestamp) else { return nil }
        // The file knows the full name; the name in its own is cut when long.
        struct Source: Decodable { let autosaveOf: String? }
        if let data = try? Data(contentsOf: url),
           let original = (try? JSONDecoder().decode(Source.self, from: data))?.autosaveOf,
           original.hasSuffix(suffix), original.count > suffix.count, !original.contains("/") {
            projectName = String(original.dropLast(suffix.count))
        }
        return (folder.deletingLastPathComponent().appendingPathComponent(projectName + suffix), date)
    }

    private static let timestampLength = "YYYY_MM_DD_HH_MM_SS".count

    private static func stem(_ projectName: String) -> String {
        var name = projectName.precomposedStringWithCanonicalMapping
        while name.utf8.count > maximumNameBytes { name.removeLast() }
        return prefix + name + "_"
    }

    private static func isTimestamp(_ text: String) -> Bool {
        text.range(of: "^[0-9]{4}(_[0-9]{2}){5}$", options: .regularExpression) != nil
    }

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy_MM_dd_HH_mm_ss"
        return formatter
    }()
}

/// Saves the open project to its autosave folder at the set interval, but
/// never while MyDAW plays or records: a save that came due meanwhile is made
/// after the stop. The whole save runs on the main thread, as playback,
/// recording, edits and external commands do, so none of them can start or
/// change the project before it is done.
@MainActor
final class AutosaveController {
    private weak var project: ProjectState?
    private var timer: Timer?
    /// The interval counts from here (time since startup, unaffected by
    /// changes of the clock).
    private var intervalStart = ProcessInfo.processInfo.systemUptime
    /// The content of the last save of either kind.
    private var savedContent: Data?
    private var hasReportedFailure = false

    init(project: ProjectState) {
        self.project = project
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.project?.updateSessionActivity()
                self?.saveIfDue()
            }
        }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .default)
        self.timer = timer
    }

    deinit { timer?.invalidate() }

    /// A project was opened or saved: `document` is what its file holds.
    func projectSaved(_ document: ProjectDocument, isNewlyOpened: Bool = false) {
        savedContent = try? document.contentData()
        if isNewlyOpened {
            intervalStart = ProcessInfo.processInfo.systemUptime
            hasReportedFailure = false
        }
    }

    /// Also called when the transport stops, so that a save due by then is
    /// made before playback can start again.
    func saveIfDue() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - intervalStart >= Double(AutosaveSettings.intervalMinutes) * 60.0,
              let project, project.canAutosave,
              let projectURL = project.currentProjectURL,
              let folder = project.projectFolderURL else { return }
        intervalStart = now
        do {
            var document = project.makeProjectDocument(projectFolderURL: folder)
            let content = try document.contentData()
            guard content != savedContent else { return }
            document.autosaveOf = projectURL.lastPathComponent
            try AutosaveFiles.write(
                document.fileData(),
                projectName: projectURL.deletingPathExtension().lastPathComponent,
                in: folder,
                keeping: AutosaveSettings.fileCount
            )
            savedContent = content
            hasReportedFailure = false
        } catch {
            print("[Autosave] failed: \(error.localizedDescription)")
            // Once, until a save works again: the user may be busy playing.
            if !hasReportedFailure {
                hasReportedFailure = true
                project.showAutosaveFailure()
            }
        }
    }
}
