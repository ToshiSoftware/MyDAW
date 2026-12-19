import AppKit

/// "Check for Updates…": asks GitHub for the latest published release of
/// MyDAW and, when it is newer than the running app, offers to open its
/// release page. Release tags are "v" + CFBundleShortVersionString
/// (e.g. v4.1.20261218.2231, made by scripts/make-release.sh), so the two
/// versions compare part by part as numbers. Nothing is downloaded or
/// installed: the user downloads MyDAW.zip from the page, as the first time.
///
/// Besides the menu, MyDAW checks by itself once a day at launch and speaks
/// up only when there is a newer version (no "latest" or error alerts). That
/// notice is a sheet on the main window, shown only while MyDAW is the active
/// app: an app-modal alert raised behind another app sat unseen and blocked
/// every action, quitting included (2026-12-19).
///
/// Testing: the default UpdateCheckTestVersion stands in for the app's own
/// version, and while it is set the launch check runs at every launch:
///   open build/MyDAW.app --args -UpdateCheckTestVersion 4.0
/// (an argument lasts for that launch only), or for every launch until removed:
///   defaults write com.tokada.MyDAW UpdateCheckTestVersion 4.0
///   defaults delete com.tokada.MyDAW UpdateCheckTestVersion
@MainActor
enum UpdateChecker {
    private static let latestReleaseAPI = URL(string: "https://api.github.com/repos/ToshiSoftware/MyDAW/releases/latest")!
    private static let releasesPage = URL(string: "https://github.com/ToshiSoftware/MyDAW/releases")!

    /// ReleaseNotes_{en,jp}.md in the repository: the changes of the
    /// latest version, in the GUI language.
    private static var releaseNotesPage: URL {
        URL(string: AppLanguage.current == .japanese
            ? "https://github.com/ToshiSoftware/MyDAW/blob/main/ReleaseNotes_jp.md"
            : "https://github.com/ToshiSoftware/MyDAW/blob/main/ReleaseNotes_en.md")!
    }

    private struct Release: Decodable {
        let tagName: String
        let htmlURL: URL

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlURL = "html_url"
        }
    }

    private static var isChecking = false
    private static let lastCheckKey = "UpdateCheckLastDate"
    private static let testVersionKey = "UpdateCheckTestVersion"
    private static let checkInterval: TimeInterval = 24 * 60 * 60
    /// Lets the start screen and the plug-in scan come up first.
    private static let launchDelay: TimeInterval = 5

    private static var testVersion: String? {
        guard let value = UserDefaults.standard.string(forKey: testVersionKey), !value.isEmpty else { return nil }
        return value
    }

    static var currentVersion: String {
        testVersion
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "0"
    }

    /// The menu command: always reports the outcome.
    static func checkForUpdates() {
        guard !isChecking else { return }
        isChecking = true
        Task {
            let result = await fetchLatestRelease()
            isChecking = false
            UserDefaults.standard.set(Date(), forKey: lastCheckKey)
            switch result {
            case .success(let release):
                showResult(release)
            case .failure(let error):
                showFailure(error)
            }
        }
    }

    /// Called once at launch: checks when the last check is a day old or
    /// more (every launch while UpdateCheckTestVersion is set), and shows
    /// an alert only for a newer version.
    static func checkAtLaunchIfDue() {
        if testVersion == nil,
           let last = UserDefaults.standard.object(forKey: lastCheckKey) as? Date,
           Date().timeIntervalSince(last) < checkInterval {
            return
        }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(launchDelay * 1_000_000_000))
            guard !isChecking else { return }
            isChecking = true
            let result = await fetchLatestRelease()
            isChecking = false
            // A failed check (offline) is tried again at the next launch.
            guard case .success(let release) = result else { return }
            UserDefaults.standard.set(Date(), forKey: lastCheckKey)
            let latest = version(of: release)
            guard isNewer(latest, than: currentVersion) else { return }
            guard let window = await waitForMainWindowReady() else { return }
            showNewVersionSheet(release, on: window)
        }
    }

    /// The main window (its title starts with "MyDAW - "; plug-in windows'
    /// titles do not).
    private static var mainWindow: NSWindow? {
        NSApp.windows.first { $0.title.hasPrefix("MyDAW - ") && $0.isVisible }
    }

    /// Waits until MyDAW is the active app, no modal session (save panel,
    /// alert) is running and the main window has no sheet, so the notice is
    /// seen and does not land on top of something else. Nil if the main
    /// window is gone.
    private static func waitForMainWindowReady() async -> NSWindow? {
        while true {
            guard let window = mainWindow else { return nil }
            if NSApp.isActive && NSApp.modalWindow == nil && window.attachedSheet == nil {
                return window
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    private static func version(of release: Release) -> String {
        release.tagName.hasPrefix("v") ? String(release.tagName.dropFirst()) : release.tagName
    }

    private static func newVersionAlert(_ release: Release) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = String(localized: "A new version of MyDAW is available.")
        alert.informativeText = String(localized: "Latest version: \(version(of: release))\nYour version: \(currentVersion)")
            + "\n\n" + String(localized: "Download MyDAW.zip from the release page and replace the app with it. Your projects and settings are kept.")
        alert.addButton(withTitle: String(localized: "Open Download Page"))
        alert.addButton(withTitle: String(localized: "Release Notes"))
        alert.addButton(withTitle: String(localized: "Later"))
        return alert
    }

    /// The launch notice as a sheet. Release Notes opens the page and shows
    /// the sheet again, so the download page can still be opened after reading.
    private static func showNewVersionSheet(_ release: Release, on window: NSWindow) {
        newVersionAlert(release).beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn {
                NSWorkspace.shared.open(release.htmlURL)
            } else if response == .alertSecondButtonReturn {
                NSWorkspace.shared.open(releaseNotesPage)
                DispatchQueue.main.async {
                    if window.isVisible && window.attachedSheet == nil {
                        showNewVersionSheet(release, on: window)
                    }
                }
            }
        }
    }

    private static func fetchLatestRelease() async -> Result<Release, Error> {
        var request = URLRequest(url: latestReleaseAPI, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("MyDAW/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                throw URLError(.badServerResponse)
            }
            return .success(try JSONDecoder().decode(Release.self, from: data))
        } catch {
            return .failure(error)
        }
    }

    /// Version strings as numbers, "v" and anything after a non-digit part
    /// left out: "v4.1.20261218.2231" → [4, 1, 20261218, 2231].
    static func versionParts(_ version: String) -> [Int] {
        let trimmed = version.hasPrefix("v") ? String(version.dropFirst()) : version
        var parts: [Int] = []
        for piece in trimmed.split(separator: ".") {
            guard let number = Int(piece) else { break }
            parts.append(number)
        }
        return parts
    }

    /// True when `latest` is a later version than `current`; missing parts count as 0.
    static func isNewer(_ latest: String, than current: String) -> Bool {
        let a = versionParts(latest), b = versionParts(current)
        guard !a.isEmpty else { return false }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    /// The menu command's answer: an alert, as the user has just asked.
    private static func showResult(_ release: Release) {
        let latest = version(of: release)
        let current = currentVersion
        if isNewer(latest, than: current) {
            let alert = newVersionAlert(release)
            // Release Notes opens the page and keeps the notice up, so the
            // download page can still be opened after reading them.
            while true {
                let response = alert.runModal()
                if response == .alertFirstButtonReturn {
                    NSWorkspace.shared.open(release.htmlURL)
                } else if response == .alertSecondButtonReturn {
                    NSWorkspace.shared.open(releaseNotesPage)
                    continue
                }
                break
            }
        } else {
            let alert = NSAlert()
            alert.messageText = String(localized: "You are using the latest version.")
            alert.informativeText = String(localized: "MyDAW \(current) is the latest version.")
            alert.addButton(withTitle: String(localized: "OK"))
            alert.runModal()
        }
    }

    private static func showFailure(_ error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Could not check for updates.")
        alert.informativeText = String(localized: "Check your internet connection and try again, or look at the release page.") + "\n\n" + error.localizedDescription
        alert.addButton(withTitle: String(localized: "OK"))
        alert.addButton(withTitle: String(localized: "Open Release Page"))
        if alert.runModal() == .alertSecondButtonReturn {
            NSWorkspace.shared.open(releasesPage)
        }
    }
}
