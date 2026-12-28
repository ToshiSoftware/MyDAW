import Foundation
import SwiftUI
#if canImport(MyPlugInCore)
import MyPlugInCore
#endif

/// The level the picture's sine is drawn at: the sound going into GAIN,
/// and a -12 dBFS sine when nothing has played for a second. Polled 30
/// times a second while the editor is visible. Main thread only.
final class OverDriveDisplayModel: ObservableObject {
    static let restingLevel = -12.0
    /// Quieter than this counts as nothing playing.
    private static let silence = -60.0
    private static let interval = 1.0 / 30
    private static let fallPerSecond = 20.0
    private static let returnPerSecond = 60.0

    @Published private(set) var level = restingLevel
    @Published private(set) var isPlaying = false
    @Published private(set) var sampleRate = 48_000.0

    private weak var kernel: OverDriveKernel?
    private let isVisible: () -> Bool
    private var silentSeconds = 1.0
    private var timer: Timer?

    init(kernel: OverDriveKernel, isVisible: @escaping () -> Bool) {
        self.kernel = kernel
        self.isVisible = isVisible
        sampleRate = kernel.sampleRate
        _ = kernel.takeDriveLevel()
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            self?.poll()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    deinit {
        timer?.invalidate()
    }

    func update(_ peak: Float) {
        let current = peak > 1e-6 ? 20 * log10(Double(peak)) : -120
        silentSeconds = current > Self.silence ? 0 : min(silentSeconds + Self.interval, 1)
        let plays = silentSeconds < 1
        var next = level
        if plays {
            next = max(current, level - Self.fallPerSecond * Self.interval, Self.silence)
        } else if level < Self.restingLevel {
            next = min(Self.restingLevel, level + Self.returnPerSecond * Self.interval)
        } else {
            next = max(Self.restingLevel, level - Self.returnPerSecond * Self.interval)
        }
        // Publish only changes: an idle display costs no redraw.
        if next != level { level = next }
        if plays != isPlaying { isPlaying = plays }
    }

    private func poll() {
        guard let kernel, isVisible() else { return }
        update(kernel.takeDriveLevel())
        if kernel.sampleRate != sampleRate { sampleRate = kernel.sampleRate }
    }
}
