import CryptoKit
import Foundation

/// What was changed in a clip's sound with an ARA plug-in: the plug-in's own
/// data, which only it can read. Kept also when the plug-in is not there.
public final class ClipARAEdit: Hashable, Sendable {
    /// See `ARAPluginCatalog`. Not the ARA factory ID: Melodyne's changes
    /// with every version.
    let plugin: String
    /// The plug-in's name for the format of `archive`.
    let archiveID: String
    /// The name the edits are stored under in `archive`.
    let objectID: String
    let archive: Data
    /// The same for the same content.
    let id: String

    init(plugin: String, archiveID: String, objectID: String, archive: Data) {
        self.plugin = plugin
        self.archiveID = archiveID
        self.objectID = objectID
        self.archive = archive
        var hash = SHA256()
        for text in [plugin, archiveID, objectID] { hash.update(data: Data((text + "/").utf8)) }
        hash.update(data: archive)
        id = hash.finalize().prefix(10).map { String(format: "%02x", $0) }.joined()
    }

    public static func == (a: ClipARAEdit, b: ClipARAEdit) -> Bool { a === b || a.id == b.id }
    public func hash(into hasher: inout Hasher) { hasher.combine(id) }

    /// The file with the edited sound of that part of the recording.
    func fileName(original: URL, start: Double, duration: Double) -> String {
        let text = [
            original.lastPathComponent.precomposedStringWithCanonicalMapping, id,
            String(Int64(saturating: (start * 1000).rounded())), String(Int64(saturating: (duration * 100_000).rounded())),
        ].joined(separator: "/")
        let name = SHA256.hash(data: Data(text.utf8)).prefix(5).map { String(format: "%02x", $0) }.joined()
        return original.deletingPathExtension().lastPathComponent + "_" + name + ".wav"
    }
}

/// `ClipARAEdit` in the project file, once for all clips that have it.
struct ClipARAEditDocument: Codable, Hashable {
    let id: String
    let plugin: String
    let archiveID: String
    let objectID: String
    /// Compressed (raw deflate).
    let data: Data

    init?(_ edit: ClipARAEdit) {
        guard let data = try? (edit.archive as NSData).compressed(using: .zlib) as Data else { return nil }
        id = edit.id
        plugin = edit.plugin
        archiveID = edit.archiveID
        objectID = edit.objectID
        self.data = data
    }

    /// Nil when the file is damaged.
    var edit: ClipARAEdit? {
        guard let archive = try? (data as NSData).decompressed(using: .zlib) as Data else { return nil }
        let edit = ClipARAEdit(plugin: plugin, archiveID: archiveID, objectID: objectID, archive: archive)
        return edit.id == id ? edit : nil
    }
}
