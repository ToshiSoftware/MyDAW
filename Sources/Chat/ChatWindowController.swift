import AppKit
import Combine
import SwiftUI

/// How the chat is shown (header menu; remembered).
enum ChatLayout: String, CaseIterable {
    /// Over the right side of the main window.
    case overlay
    /// A column at the right of the main window; the arranger and mixer
    /// get narrower.
    case docked
    /// Its own window, which can sit beside MyDAW or on another display.
    case floating

    static let key = "MyDAW.chatLayout"

    var title: String {
        switch self {
        case .overlay: return String(localized: "Overlay")
        case .docked: return String(localized: "Side Panel")
        case .floating: return String(localized: "Floating Window")
        }
    }

    var symbol: String {
        switch self {
        case .overlay: return "rectangle.righthalf.inset.filled"
        case .docked: return "sidebar.right"
        case .floating: return "macwindow.on.rectangle"
        }
    }
}

/// The chat's own window for `ChatLayout.floating`. Same stacking as plug-in
/// windows: above MyDAW while it is active, just above MyDAW's window when
/// another app comes forward (AudioEngineManager.setPluginWindowsFloating).
@MainActor
final class ChatWindowController: NSObject, NSWindowDelegate {
    static let shared = ChatWindowController()
    /// Also how MyDAW's shortcuts tell the chat window from plug-in windows
    /// (both use the plug-in window identifier).
    static let autosaveName = "MyDAW.ChatWindow"

    private var window: NSWindow?
    private var cancellables: Set<AnyCancellable> = []
    private var isClosingFromModel = false

    func start(chat: ChatCenter) {
        guard cancellables.isEmpty else { return }
        chat.$isVisible.combineLatest(chat.$layout)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] visible, layout in
                self?.update(chat: chat, visible: visible && layout == .floating)
            }
            .store(in: &cancellables)
    }

    private func update(chat: ChatCenter, visible: Bool) {
        if visible {
            let window = self.window ?? makeWindow(chat: chat)
            self.window = window
            window.level = NSApp.isActive ? .floating : .normal
            window.makeKeyAndOrderFront(nil)
        } else if let window, window.isVisible {
            isClosingFromModel = true
            window.orderOut(nil)
            isClosingFromModel = false
        }
    }

    private func makeWindow(chat: ChatCenter) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.title = String(localized: "Chat")
        window.contentView = NSHostingView(rootView: ChatPanelView(chat: chat))
        window.minSize = NSSize(width: 300, height: 320)
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(red: 0.12, green: 0.13, blue: 0.15, alpha: 1)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.identifier = AudioEngineManager.pluginWindowIdentifier
        window.collectionBehavior.insert(.moveToActiveSpace)
        if !window.setFrameUsingName(Self.autosaveName) {
            // First time: beside the right edge of MyDAW's main window.
            if let main = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.level == .normal }) {
                let frame = main.frame
                let origin = NSPoint(x: frame.maxX - 440, y: frame.maxY - 700)
                window.setFrameOrigin(origin)
            } else {
                window.center()
            }
        }
        window.setFrameAutosaveName(Self.autosaveName)
        return window
    }

    func windowWillClose(_ notification: Notification) {
        guard !isClosingFromModel else { return }
        ChatCenter.shared.isVisible = false
    }
}
