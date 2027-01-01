import AppKit
import SwiftUI

/// Makes the snap buttons blink while the mouse does something the grid has a
/// say in: from there until the button is let go. The places that snap report
/// it, so what ignores the grid (snap off, a clip kept at its time with ⇧)
/// does not blink.
@MainActor
final class SnapIndicator: ObservableObject {
    static let shared = SnapIndicator()

    /// The buttons are shown dimmed.
    @Published private(set) var isDimmed = false

    /// Seconds between the changes.
    static let interval = 0.2
    private var timer: Timer?
    private var changedAt = 0.0
    var isMousePressed: () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 }

    /// Something was just put on the grid. Without the mouse (a menu, a key,
    /// external control) nothing blinks.
    func noteSnap() {
        guard timer == nil, isMousePressed() else { return }
        // Dimmed at once: also a short click shows.
        isDimmed = true
        changedAt = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 0.03, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // Common modes: also while a view tracks the mouse itself.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        guard isMousePressed() else {
            timer?.invalidate()
            timer = nil
            isDimmed = false
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - changedAt >= Self.interval else { return }
        changedAt = now
        isDimmed.toggle()
    }
}

/// The blinking of a snap button. Only this observes the indicator, so a
/// blink draws nothing else again.
struct SnapBlink: ViewModifier {
    let isSnapping: Bool
    @ObservedObject private var indicator = SnapIndicator.shared

    init(isSnapping: Bool) { self.isSnapping = isSnapping }

    func body(content: Content) -> some View {
        content.opacity(isSnapping && indicator.isDimmed ? 0.25 : 1)
    }
}
