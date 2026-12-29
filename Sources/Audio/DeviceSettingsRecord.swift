import Foundation

/// The Mac's audio settings MyDAW replaced while it runs, kept on disk so
/// that the next launch can put them back when this one ends abnormally.
/// Devices are named by UID: their IDs change when they are reconnected.
struct DeviceSettingsRecord: Codable, Equatable {
    struct Change<Value: Codable & Equatable>: Codable, Equatable {
        /// What was there before MyDAW.
        var original: Value
        /// What MyDAW set.
        var changed: Value

        /// The value to put back later, given the one there now. If it is no
        /// longer what MyDAW set, the user has chosen it since: it stays.
        func original(ifStill current: Value?) -> Value? {
            current == changed ? original : nil
        }
    }

    var processID: Int32
    var processStart: Double
    var savedAt: Date
    var input: Change<String>?
    var output: Change<String>?
    /// By device UID.
    var sampleRates: [String: Change<Double>]

    static var defaultFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MyDAW/AudioDevices", isDirectory: true)
    }

    /// Writes this process's record.
    static func write(input: Change<String>?, output: Change<String>?, sampleRates: [String: Change<Double>], to folder: URL = defaultFolder) {
        let processID = ProcessInfo.processInfo.processIdentifier
        let record = DeviceSettingsRecord(
            processID: processID,
            processStart: SessionLog.startTime(of: processID) ?? 0,
            savedAt: Date(),
            input: input,
            output: output,
            sampleRates: sampleRates
        )
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(record).write(to: ownFile(in: folder), options: .atomic)
        } catch {
            print("[Audio] the replaced device settings were not recorded: \(error.localizedDescription)")
        }
    }

    /// The settings are back, or a relaunched MyDAW has taken them over.
    static func removeOwn(in folder: URL = defaultFolder) {
        try? FileManager.default.removeItem(at: ownFile(in: folder))
    }

    /// The newest record whose process has gone.
    static func abandoned(in folder: URL = defaultFolder) -> DeviceSettingsRecord? {
        abandonedFiles(in: folder).map(\.record).max { $0.savedAt < $1.savedAt }
    }

    static func removeAbandoned(in folder: URL = defaultFolder) {
        for (url, _) in abandonedFiles(in: folder) { try? FileManager.default.removeItem(at: url) }
    }

    private static func ownFile(in folder: URL) -> URL {
        folder.appendingPathComponent("\(ProcessInfo.processInfo.processIdentifier).json")
    }

    private static func abandonedFiles(in folder: URL) -> [(url: URL, record: DeviceSettingsRecord)] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { url in
            guard url.pathExtension == "json",
                  let data = try? Data(contentsOf: url),
                  let record = try? JSONDecoder().decode(DeviceSettingsRecord.self, from: data),
                  !SessionLog.isRunning(record.processID, startedAt: record.processStart) else { return nil }
            return (url, record)
        }
    }
}
