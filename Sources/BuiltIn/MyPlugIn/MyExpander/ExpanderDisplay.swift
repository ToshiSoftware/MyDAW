import Foundation
import SwiftUI
#if canImport(MyPlugInCore)
import MyPlugInCore
#endif

/// The graph's level mark and the GR meter, polled 30 times a second while
/// the editor is visible. Main thread only.
final class ExpanderDisplayModel: ObservableObject {
    /// Input level in dB: rises at once, falls like the level meters.
    @Published private(set) var level = -120.0
    /// Gain now in dB (<= 0), as it is: opening and closing must be seen.
    @Published private(set) var reduction = 0.0

    private static let interval = 1.0 / 30
    private static let fallPerSecond = 40.0

    private weak var kernel: ExpanderKernel?
    private let isVisible: () -> Bool
    private var timer: Timer?

    init(kernel: ExpanderKernel, isVisible: @escaping () -> Bool) {
        self.kernel = kernel
        self.isVisible = isVisible
        _ = kernel.takeReadings()
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            self?.poll()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    deinit {
        timer?.invalidate()
    }

    func update(_ readings: ExpanderReadings) {
        let current = readings.level > 1e-6 ? 20 * log10(Double(readings.level)) : -120
        let level = max(current, max(self.level - Self.fallPerSecond * Self.interval, -120))
        let reduction = Double(readings.reduction)
        // Publish only changes: an idle display costs no redraw.
        if level != self.level { self.level = level }
        if reduction != self.reduction { self.reduction = reduction }
    }

    private func poll() {
        guard let kernel, isVisible() else { return }
        update(kernel.takeReadings())
    }
}
