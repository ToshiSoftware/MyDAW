import AppKit
import AudioToolbox

/// Arrow keys for a plug-in window whose Audio Unit may want them (a list it
/// moves through). MyDAW sees the keys first and uses ← itself, so it offers
/// them to the unit over a message channel; a key the unit does not take goes
/// on as usual. Windows of other plug-ins are not affected. Own Audio Units
/// hold the same names; never change them.
@MainActor
enum EditorArrowKeys {
    private nonisolated static let channelName = "MyDAW.editorKeys"
    private nonisolated static let wantsKey = "wantsArrows"
    private nonisolated static let arrowKey = "arrow"
    /// Only MyDAW's own Audio Units are asked.
    private static let ownManufacturer: OSType = 0x4D79_4441 // 'MyDA'
    private static let arrows: [UInt16: String] = [123: "left", 124: "right", 125: "down", 126: "up"]

    private final class Connection: @unchecked Sendable {
        /// Used on `queue` only.
        var channel: AUMessageChannel?
        /// Main thread: the unit knows the channel.
        var isKnown = false
        /// Calls wait for the unit's process, so never on the main thread;
        /// in order, one key after the other.
        let queue = DispatchQueue(label: "MyDAW.editorKeys", qos: .userInteractive)
    }

    private struct Unit: @unchecked Sendable { let unit: AUAudioUnit }
    private struct Key: @unchecked Sendable { let event: NSEvent }

    private static let connections = NSMapTable<NSWindow, Connection>.weakToStrongObjects()
    /// A key the unit did not take is going round again.
    private static var isPassingOn = false

    static func connect(_ unit: AUAudioUnit, window: NSWindow) {
        guard unit.componentDescription.componentManufacturer == ownManufacturer else { return }
        let connection = Connection()
        connections.setObject(connection, forKey: window)
        let box = Unit(unit: unit)
        connection.queue.async {
            _ = ObjCExceptionCatcher.run {
                // Declared as never nil, but it is when the unit's process
                // does not answer; called directly, that ends MyDAW.
                let selector = NSSelectorFromString("messageChannelFor:")
                guard box.unit.responds(to: selector),
                      let found = box.unit.perform(selector, with: channelName)?.takeUnretainedValue(),
                      let channel = found as? AUMessageChannel else { return }
                // Without this answer the unit does not know the channel.
                guard channel.callAudioUnit?([:])[wantsKey] is Bool else { return }
                connection.channel = channel
                DispatchQueue.main.async { connection.isKnown = true }
            }
        }
    }

    /// True when the key was offered to the window's plug-in (and comes back
    /// if it is not wanted).
    static func handle(_ event: NSEvent) -> Bool {
        guard !isPassingOn, let arrow = arrows[event.keyCode],
              let window = event.window, window.attachedSheet == nil,
              let connection = connections.object(forKey: window), connection.isKnown else { return false }
        let key = Key(event: event)
        connection.queue.async {
            var isTaken = false
            _ = ObjCExceptionCatcher.run {
                isTaken = connection.channel?.callAudioUnit?([arrowKey: arrow])[wantsKey] as? Bool ?? false
            }
            guard !isTaken else { return }
            DispatchQueue.main.async {
                isPassingOn = true
                NSApp.sendEvent(key.event)
                isPassingOn = false
            }
        }
        return true
    }
}
