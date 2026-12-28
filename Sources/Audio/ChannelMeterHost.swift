import AppKit
import AudioToolbox
import SwiftUI

/// The channel shown in the channel meter.
enum ChannelMeterTarget: Hashable {
    case track(UUID)
    case fx(UUID)
    case master
}

/// The channel meter opened from the mixer's meter buttons: one window that
/// shows one channel at a time (docs/CHANNEL_METER_PLAN_jp.md).
///
/// Nothing is wired or tapped to meter a channel: units already in its path
/// hand their audio over while they are told to, so switching channels never
/// touches the audio, even while playing or recording.
@MainActor
final class ChannelMeterHost: NSObject, ObservableObject, NSWindowDelegate {
    private static let windowAutosaveName = "MyDAWChannelMeterWindow"
    private static let inputTypeKey = "ChannelMeterInputType"
    private static let outputTypeKey = "ChannelMeterOutputType"
    private static let sourceKey = "ChannelMeterGraph"
    private static let holdKey = "ChannelMeterHoldForever"

    /// Only the meter buttons observe this, not the whole mixer.
    @Published private(set) var target: ChannelMeterTarget?

    weak var engine: AudioEngineManager?

    private let analyzer = ChannelMeterAnalyzer()
    private var window: NSWindow?
    private var view: ChannelMeterView?
    private var timer: Timer?
    private var meteredInput: AUAudioUnit?
    private var meteredOutput: AUAudioUnit?
    private var sampleRate = 0.0
    /// Counts channel switches; a reading of the channel before is dropped.
    private var generation = 0
    private var isMeasuring = false

    /// A meter button: shows that channel, or hides the meter when it is
    /// already the one shown.
    func toggle(_ newTarget: ChannelMeterTarget) {
        if target == newTarget { hide() } else { show(newTarget) }
    }

    private func show(_ newTarget: ChannelMeterTarget) {
        guard let engine, let info = engine.channelMeterInfo(newTarget) else { return }
        let view = makeWindowIfNeeded()
        target = newTarget
        restart(rate: engine.hardwareSampleRate)
        view.show(name: info.name, color: NSColor(info.color))
        // The main window stays key: the meter is only looked at.
        window?.orderFront(nil)
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func hide() {
        timer?.invalidate()
        timer = nil
        follow(input: nil, output: nil)
        window?.orderOut(nil)
        target = nil
    }

    private func restart(rate: Double) {
        generation += 1
        isMeasuring = false
        sampleRate = rate
        followTarget()
        analyzer.restart(sampleRate: rate)
        view?.clearReading()
    }

    private func tick() {
        guard let engine, let target else { return }
        // The channel was deleted, or another project opened.
        guard let info = engine.channelMeterInfo(target) else { return hide() }
        view?.show(name: info.name, color: NSColor(info.color))
        if engine.hardwareSampleRate != sampleRate { restart(rate: engine.hardwareSampleRate) }
        followTarget()
        guard !isMeasuring else { return }
        isMeasuring = true
        let generation = self.generation
        analyzer.update(at: ProcessInfo.processInfo.systemUptime) { [weak self] reading in
            guard let self, self.generation == generation else { return }
            self.isMeasuring = false
            self.view?.reading = reading
        }
    }

    /// The channel's units may be new ones since the last look.
    private func followTarget() {
        guard let engine, let target else { return }
        let units = engine.channelMeterUnits(target)
        follow(input: units.input, output: units.output)
    }

    private func follow(input: AUAudioUnit?, output: AUAudioUnit?) {
        if input !== meteredInput {
            Self.setMetered(meteredInput, false)
            Self.setMetered(input, true)
            meteredInput = input
        }
        if output !== meteredOutput {
            Self.setMetered(meteredOutput, false)
            Self.setMetered(output, true)
            meteredOutput = output
        }
    }

    private static func setMetered(_ unit: AUAudioUnit?, _ isMetered: Bool) {
        (unit as? MonoDownmixAudioUnit)?.isMetered = isMetered
        (unit as? DelayCompensationAudioUnit)?.isMetered = isMetered
        (unit as? VolumeAutomationAudioUnit)?.isMetered = isMetered
    }

    // MARK: Window

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        hide()
        return false
    }

    private func makeWindowIfNeeded() -> ChannelMeterView {
        if let view { return view }
        let defaults = UserDefaults.standard
        let view = ChannelMeterView(frame: NSRect(origin: .zero, size: ChannelMeterView.size))
        view.inputType = ChannelMeterType(rawValue: defaults.integer(forKey: Self.inputTypeKey)) ?? .peak
        view.outputType = ChannelMeterType(rawValue: defaults.integer(forKey: Self.outputTypeKey)) ?? .peak
        view.source = ChannelMeterGraphSource(rawValue: defaults.integer(forKey: Self.sourceKey)) ?? .output
        view.holdsForever = defaults.bool(forKey: Self.holdKey)
        analyzer.setSource(view.source)
        analyzer.setHoldsForever(view.holdsForever)
        view.onChange = { [weak self, weak view] in
            guard let self, let view else { return }
            defaults.set(view.inputType.rawValue, forKey: Self.inputTypeKey)
            defaults.set(view.outputType.rawValue, forKey: Self.outputTypeKey)
            defaults.set(view.source.rawValue, forKey: Self.sourceKey)
            defaults.set(view.holdsForever, forKey: Self.holdKey)
            self.analyzer.setSource(view.source)
            self.analyzer.setHoldsForever(view.holdsForever)
        }
        view.onResetInput = { [analyzer] in analyzer.resetInput() }
        view.onResetOutput = { [analyzer] in analyzer.resetOutput() }
        view.onResetHolds = { [analyzer] in analyzer.resetHolds() }

        let window = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = String(localized: "Channel Meter")
        window.contentView = view
        window.isReleasedWhenClosed = false
        window.delegate = self
        // As plug-in windows: Space runs the transport, above the main
        // window, visible while MyDAW is in the background.
        window.identifier = AudioEngineManager.pluginWindowIdentifier
        window.level = NSApp.isActive ? .floating : .normal
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.center()
        window.setFrameAutosaveName(Self.windowAutosaveName)
        self.window = window
        self.view = view
        return view
    }
}

/// The mixer strip's meter button.
struct ChannelMeterButton: View {
    @ObservedObject var host: ChannelMeterHost
    let target: ChannelMeterTarget

    var body: some View {
        let isOn = host.target == target
        Button(action: { host.toggle(target) }) {
            Image(systemName: "chart.bar.fill")
                .font(.system(size: 9, weight: .bold))
                .foregroundColor(isOn ? .black : Color.green.opacity(0.75))
                .frame(width: 24, height: 18)
                .background(isOn ? Color.green : Color.white.opacity(0.08))
                .cornerRadius(3)
        }
        .buttonStyle(.plain)
        .help("Channel Meter")
        .accessibilityLabel("Channel Meter")
    }
}
