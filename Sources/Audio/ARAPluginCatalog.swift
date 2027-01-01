import AudioToolbox

/// The ARA plug-ins MyDAW edits clips with: those tested with it. To be
/// listed, one must leave a sound without edits as it is, report changes,
/// save and restore the edits of one clip, and render them to a file.
/// Where plug-ins differ, they are asked (ARAHost.mm), not told by name.
struct ARAPlugin: Hashable, Sendable {
    /// In project files; never to be changed.
    let id: String
    let name: String
    let type: OSType
    let subtype: OSType
    let manufacturer: OSType

    static let all = [
        ARAPlugin(id: "celemony.melodyne", name: "Melodyne", type: code("aumf"), subtype: code("MPLG"), manufacturer: code("CLMY")),
    ]

    static func named(_ id: String) -> ARAPlugin? { all.first { $0.id == id } }

    private static func code(_ text: String) -> OSType { text.utf8.reduce(0) { $0 << 8 | OSType($1) } }

    var isInstalled: Bool {
        var description = AudioComponentDescription(
            componentType: type, componentSubType: subtype, componentManufacturer: manufacturer,
            componentFlags: 0, componentFlagsMask: 0)
        return AudioComponentFindNext(nil, &description) != nil
    }
}
