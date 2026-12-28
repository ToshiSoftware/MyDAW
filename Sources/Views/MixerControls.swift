import SwiftUI
import AppKit
import Combine

/// dB conversions and the fader/meter taper shared by every mixer control.
enum MixerScale {
    /// Fader travel: 0 dB sits at 84%,
    /// the region around unity is widest, low levels are compressed.
    private static let taper: [(db: Double, fraction: Double)] = [
        (-96, 0.0), (-72, 0.04), (-48, 0.126), (-36, 0.231), (-24, 0.391),
        (-12, 0.551), (-6, 0.68), (0, 0.84), (6, 1.0)
    ]
    /// Fader labels, the most useful first.
    static let ticks: [Double] = [0, -72, 6, -24, -12, -48, -6, -36]
    static let floorDecibels = -96.0

    static func decibels(forGain gain: Float) -> Double {
        gain > 0 ? 20 * log10(Double(gain)) : -.infinity
    }

    static func gain(forDecibels db: Double) -> Float {
        db <= floorDecibels ? 0 : Float(pow(10, db / 20))
    }

    static func fraction(forDecibels db: Double) -> Double {
        guard db > taper[0].db else { return 0 }
        guard db < taper[taper.count - 1].db else { return 1 }
        for (lower, upper) in zip(taper, taper.dropFirst()) where db <= upper.db {
            return lower.fraction + (db - lower.db) / (upper.db - lower.db) * (upper.fraction - lower.fraction)
        }
        return 1
    }

    static func decibels(forFraction fraction: Double) -> Double {
        guard fraction > 0 else { return -.infinity }
        guard fraction < 1 else { return taper[taper.count - 1].db }
        for (lower, upper) in zip(taper, taper.dropFirst()) where fraction <= upper.fraction {
            return lower.db + (fraction - lower.fraction) / (upper.fraction - lower.fraction) * (upper.db - lower.db)
        }
        return taper[taper.count - 1].db
    }

    static func fraction(forGain gain: Float) -> Double {
        fraction(forDecibels: decibels(forGain: gain))
    }

    static func gain(forFraction fraction: Double) -> Float {
        let db = decibels(forFraction: fraction)
        return db.isFinite ? gain(forDecibels: db) : 0
    }

    static func label(forGain gain: Float) -> String {
        let db = decibels(forGain: gain)
        guard db.isFinite, db > floorDecibels else { return "-∞" }
        if abs(db) < 0.05 { return "0dB" }
        return String(format: db > 0 ? "+%.1f" : "%.1f", db)
    }

    /// Accepts "-3.5", "+2", "0", "-inf", "-∞".
    static func gain(parsing text: String) -> Float? {
        let trimmed = text.trimmingCharacters(in: .whitespaces).lowercased()
            .replacingOccurrences(of: "db", with: "")
        if trimmed.contains("inf") || trimmed.contains("∞") { return 0 }
        // Double() also takes "nan" and "1e300": a fader must never hold those.
        guard let db = Double(trimmed), db.isFinite else { return nil }
        return min(MixerGain.maximum, gain(forDecibels: db))
    }

    static func panLabel(_ pan: Float) -> String {
        let amount = Int((abs(pan) * 100).rounded())
        if amount == 0 { return "<C>" }
        return pan < 0 ? "L\(amount)" : "R\(amount)"
    }

    /// Accepts "C", "L56", "R20", or -100...100.
    static func pan(parsing text: String) -> Float? {
        let trimmed = text.trimmingCharacters(in: .whitespaces).uppercased()
            .replacingOccurrences(of: "<", with: "").replacingOccurrences(of: ">", with: "")
        if trimmed == "C" || trimmed.isEmpty { return 0 }
        let sign: Float = trimmed.hasPrefix("L") ? -1 : 1
        let digits = trimmed.hasPrefix("L") || trimmed.hasPrefix("R") ? String(trimmed.dropFirst()) : trimmed
        guard let value = Float(digits) else { return nil }
        return max(-1, min(1, sign * value / 100))
    }
}

/// Text that turns into a field on double-click; Return commits, Esc cancels.
struct EditableValueText: View {
    let text: String
    let onCommit: (String) -> Void
    var font: Font = .system(size: 10, weight: .semibold, design: .monospaced)
    /// Colour of the text when not editing (the edit field stays white on dark).
    var textColor: Color = .white.opacity(0.9)
    @State private var isEditing = false
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        Group {
            if isEditing {
                TextField("", text: $draft)
                    .textFieldStyle(.plain)
                    .multilineTextAlignment(.center)
                    .font(font)
                    .focused($focused)
                    .onSubmit { finish(commit: true) }
                    .onExitCommand { finish(commit: false) }
                    .onChange(of: focused) { isFocused in
                        if !isFocused { finish(commit: true) }
                    }
                    .background(Color.black.opacity(0.6))
                    .foregroundColor(.white.opacity(0.9))
            } else {
                Text(text)
                    .font(font)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        draft = text
                        isEditing = true
                        DispatchQueue.main.async { focused = true }
                    }
                    // A single click stays here too, so it does not reach
                    // the mixer channel behind (and change its selection).
                    .onTapGesture {}
                    .foregroundColor(textColor)
            }
        }
    }

    private func finish(commit: Bool) {
        guard isEditing else { return }
        isEditing = false
        if commit { onCommit(draft) }
    }
}

/// Vertical volume fader on the dB taper. Drag is relative (clicking does
/// not jump), ⌘-drag is fine, ⌥-click resets to 0 dB. A click is taken
/// here too, so it never reaches the channel behind (which would select it).
struct VolumeFader: View {
    @Binding var gain: Float
    var tint: Color = .cyan
    var onChange: () -> Void = {}
    /// After a drag or a ⌥-click.
    var onEnd: () -> Void = {}
    @State private var dragStartFraction: Double?

    var body: some View {
        GeometryReader { geometry in
            let capHeight: CGFloat = 30
            let travel = max(1, geometry.size.height - capHeight)
            let fraction = MixerScale.fraction(forGain: gain)
            ZStack(alignment: .top) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.black.opacity(0.75))
                    .frame(width: 4)
                    .padding(.vertical, capHeight / 2)
                faderCap
                    .frame(height: capHeight)
                    .offset(y: CGFloat(1 - fraction) * travel)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard dragStartFraction != nil || value.translation.height != 0 else { return }
                        let start = dragStartFraction ?? MixerScale.fraction(forGain: gain)
                        if dragStartFraction == nil { dragStartFraction = start }
                        let fine = NSEvent.modifierFlags.contains(.command) ? 0.15 : 1.0
                        let next = min(1, max(0, start - Double(value.translation.height / travel) * fine))
                        gain = MixerScale.gain(forFraction: next)
                        onChange()
                    }
                    .onEnded { _ in
                        dragStartFraction = nil
                        onEnd()
                    }
            )
            .simultaneousGesture(
                TapGesture().modifiers(.option).onEnded {
                    gain = MixerGain.unity
                    onChange()
                    onEnd()
                }
            )
        }
    }

    private var faderCap: some View {
        RoundedRectangle(cornerRadius: 3)
            .fill(LinearGradient(
                colors: [tint.opacity(0.95), tint.opacity(0.45), tint.opacity(0.95)],
                startPoint: .top,
                endPoint: .bottom
            ))
            .overlay(
                VStack(spacing: 3) {
                    ForEach(0..<5, id: \.self) { index in
                        Rectangle()
                            .fill(index == 2 ? Color.white : Color.black.opacity(0.35))
                            .frame(height: 1)
                    }
                }
                .padding(.horizontal, 3)
            )
            .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.black.opacity(0.6), lineWidth: 1))
            .frame(width: 22)
            .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
    }
}

/// dB labels aligned with the fader/meter taper. A short fader leaves out
/// the labels that would overlap a more useful one.
struct FaderScale: View {
    var capHeight: CGFloat = 30

    private func visibleTicks(travel: CGFloat) -> [Double] {
        let minimumDistance: CGFloat = 6.5
        var visible: [Double] = []
        for db in MixerScale.ticks {
            let fraction = MixerScale.fraction(forDecibels: db)
            let overlaps = visible.contains {
                abs(CGFloat(MixerScale.fraction(forDecibels: $0) - fraction)) * travel < minimumDistance
            }
            if !overlaps { visible.append(db) }
        }
        return visible
    }

    var body: some View {
        GeometryReader { geometry in
            let travel = max(1, geometry.size.height - capHeight)
            ForEach(visibleTicks(travel: travel), id: \.self) { db in
                Text(db > 0 ? "+\(Int(db))" : "\(Int(db))")
                    .font(.system(size: 7, weight: .medium, design: .monospaced))
                    .foregroundColor(.white.opacity(db == 0 ? 0.85 : 0.5))
                    .frame(width: geometry.size.width, alignment: .trailing)
                    .position(
                        x: geometry.size.width / 2,
                        y: capHeight / 2 + CGFloat(1 - MixerScale.fraction(forDecibels: db)) * travel
                    )
            }
        }
    }
}

/// Horizontal pan bar: fill grows from the centre, drag sideways,
/// ⌥-click centres.
struct PanControl: View {
    @Binding var pan: Float
    var tint: Color = .cyan
    var onChange: () -> Void = {}
    /// After a drag or a ⌥-click.
    var onEnd: () -> Void = {}
    @State private var dragStartPan: Float?

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let center = width / 2
            let x = center + CGFloat(pan) * center
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2).fill(Color.black.opacity(0.75))
                Rectangle()
                    .fill(tint.opacity(0.85))
                    .frame(width: max(1, abs(x - center)))
                    .offset(x: min(x, center))
                Rectangle()
                    .fill(Color.white.opacity(0.9))
                    .frame(width: 2)
                    .offset(x: x - 1)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard dragStartPan != nil || value.translation.width != 0 else { return }
                        let start = dragStartPan ?? pan
                        if dragStartPan == nil { dragStartPan = start }
                        let fine: Float = NSEvent.modifierFlags.contains(.command) ? 0.15 : 1.0
                        pan = max(-1, min(1, start + Float(value.translation.width / center) * fine))
                        onChange()
                    }
                    .onEnded { _ in
                        dragStartPan = nil
                        onEnd()
                    }
            )
            .simultaneousGesture(
                TapGesture().modifiers(.option).onEnded {
                    pan = 0
                    onChange()
                    onEnd()
                }
            )
        }
        .frame(height: 10)
    }
}

/// Horizontal send level on the same dB taper as the faders.
struct SendLevelBar: View {
    let gain: Float
    var tint: Color = .purple
    let onSet: (Float) -> Void
    /// After a drag or a ⌥-click.
    var onEnd: () -> Void = {}
    @State private var dragStartFraction: Double?

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let fraction = MixerScale.fraction(forGain: gain)
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2).fill(Color.black.opacity(0.75))
                RoundedRectangle(cornerRadius: 2)
                    .fill(tint.opacity(0.9))
                    .frame(width: CGFloat(fraction) * width)
                Rectangle()
                    .fill(Color.white.opacity(0.35))
                    .frame(width: 1)
                    .offset(x: CGFloat(MixerScale.fraction(forDecibels: 0)) * width)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard dragStartFraction != nil || value.translation.width != 0 else { return }
                        let start = dragStartFraction ?? fraction
                        if dragStartFraction == nil { dragStartFraction = start }
                        let fine = NSEvent.modifierFlags.contains(.command) ? 0.15 : 1.0
                        let next = min(1, max(0, start + Double(value.translation.width / width) * fine))
                        onSet(MixerScale.gain(forFraction: next))
                    }
                    .onEnded { _ in
                        dragStartFraction = nil
                        onEnd()
                    }
            )
            .simultaneousGesture(
                TapGesture().modifiers(.option).onEnded {
                    onSet(MixerGain.unity)
                    onEnd()
                }
            )
        }
        .frame(height: 6)
    }
}

// MARK: - AppKit meters

// The meters are plain AppKit views, outside SwiftUI. They change up to 30
// times a second; any SwiftUI view changing that often — even one in a
// hosting view of its own — made SwiftUI lay out the whole main window again
// (every clip, strip and header). On a large project that kept the main thread
// busy and clicks answered about half a second late. An AppKit view only
// redraws itself. SwiftUI gets the meter object as a plain reference, so it
// does not observe it.

/// A strip's L/R meter: two bars on the fader taper with a peak-hold line.
/// `showsInput`: the record input on both sides instead of the output.
final class StereoMeterNSView: NSView {
    var capHeight: CGFloat = 30
    var showsInput = false {
        didSet { if showsInput != oldValue { refresh() } }
    }
    var meter: TrackMeter? {
        didSet {
            guard meter !== oldValue else { return }
            subscription = meter?.objectWillChange.sink { [weak self] _ in
                // objectWillChange comes before the new value is stored.
                DispatchQueue.main.async { self?.refresh() }
            }
            refresh()
        }
    }
    private var subscription: AnyCancellable?
    private var peak = StereoPeak.zero
    private var hold = StereoPeak.zero
    private var holdSince = Date()

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func refresh() {
        guard let meter else { return }
        let newPeak = showsInput
            ? StereoPeak(left: meter.inputPeak, right: meter.inputPeak)
            : meter.outputPeak
        guard newPeak != peak else { return }
        peak = newPeak
        let now = Date()
        if newPeak.left >= hold.left || newPeak.right >= hold.right || now.timeIntervalSince(holdSince) > 1.5 {
            hold = now.timeIntervalSince(holdSince) > 1.5 ? newPeak : hold.merged(with: newPeak)
            holdSince = now
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let travel = max(1, bounds.height - capHeight)
        let bottom = capHeight / 2
        let barWidth: CGFloat = 5
        let left = (bounds.width - (barWidth * 2 + 1)) / 2
        drawBar(x: left, width: barWidth, bottom: bottom, travel: travel, level: peak.left, hold: hold.left)
        drawBar(x: left + barWidth + 1, width: barWidth, bottom: bottom, travel: travel, level: peak.right, hold: hold.right)
    }

    private func drawBar(x: CGFloat, width: CGFloat, bottom: CGFloat, travel: CGFloat, level: Float, hold: Float) {
        NSColor.black.withAlphaComponent(0.75).setFill()
        NSRect(x: x, y: bottom, width: width, height: travel).fill()
        let height = CGFloat(MixerScale.fraction(forGain: level)) * travel
        let yellow = CGFloat(MixerScale.fraction(forDecibels: -12)) * travel
        let red = CGFloat(MixerScale.fraction(forDecibels: -6)) * travel
        let bands: [(from: CGFloat, to: CGFloat, color: NSColor)] = [
            (0, yellow, .systemGreen), (yellow, red, .systemYellow), (red, travel, .systemRed)
        ]
        for band in bands where height > band.from {
            band.color.setFill()
            NSRect(x: x, y: bottom + band.from, width: width, height: min(height, band.to) - band.from).fill()
        }
        if hold > 0.0001 {
            NSColor.white.withAlphaComponent(0.85).setFill()
            let y = bottom + CGFloat(MixerScale.fraction(forGain: hold)) * travel
            NSRect(x: x, y: min(y, bottom + travel) - 1, width: width, height: 1).fill()
        }
    }
}

struct StereoMeterView: NSViewRepresentable {
    let meter: TrackMeter
    var showsInput = false

    func makeNSView(context: Context) -> StereoMeterNSView {
        let view = StereoMeterNSView()
        view.meter = meter
        view.showsInput = showsInput
        return view
    }

    func updateNSView(_ view: StereoMeterNSView, context: Context) {
        view.meter = meter
        view.showsInput = showsInput
    }
}

/// The track header's meter: "OUT" (or "REC IN") and the level in dB above a
/// horizontal green/yellow/red bar.
final class LevelMeterNSView: NSView {
    static let height: CGFloat = 18

    var isRecordArmed = false {
        didSet { if isRecordArmed != oldValue { refresh(force: true) } }
    }
    var meter: TrackMeter? {
        didSet {
            guard meter !== oldValue else { return }
            subscription = meter?.objectWillChange.sink { [weak self] _ in
                DispatchQueue.main.async { self?.refresh(force: false) }
            }
            refresh(force: true)
        }
    }
    private var subscription: AnyCancellable?
    private var peak: Float = -1

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func refresh(force: Bool) {
        guard let meter else { return }
        let newPeak = isRecordArmed ? meter.inputPeak : meter.outputPeak.maximum
        guard force || newPeak != peak else { return }
        peak = newPeak
        needsDisplay = true
    }

    // Meter scale: the top 24 dB get almost half the length, lower levels
    // are progressively compressed.
    private static let scale: [(db: Double, fraction: Double)] = [
        (-60, 0.0), (-50, 0.09), (-45, 0.16), (-40, 0.2267), (-35, 0.2967),
        (-30, 0.3667), (-24, 0.4567), (-21, 0.5267), (-18, 0.5967), (-15, 0.6633),
        (-12, 0.73), (-9, 0.7967), (-6, 0.8667), (-3, 0.93), (0, 1.0)
    ]

    static func fraction(forDecibels db: Double) -> CGFloat {
        guard db > scale[0].db else { return 0 }
        guard db < 0 else { return 1 }
        for (lower, upper) in zip(scale, scale.dropFirst()) where db <= upper.db {
            let t = (db - lower.db) / (upper.db - lower.db)
            return CGFloat(lower.fraction + t * (upper.fraction - lower.fraction))
        }
        return 1
    }

    override func draw(_ dirtyRect: NSRect) {
        let level = max(0, peak)
        let decibels = level > 0.001 ? 20.0 * log10(Double(level)) : -60.0
        let label = isRecordArmed ? "REC IN" : "OUT"

        let labelAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 7, weight: .bold),
            .foregroundColor: isRecordArmed ? NSColor.systemRed : NSColor.white.withAlphaComponent(0.4)
        ]
        NSAttributedString(string: label, attributes: labelAttributes).draw(at: NSPoint(x: 0, y: 0))

        let valueColor: NSColor = decibels >= -6.0 ? .systemRed : (decibels >= -12.0 ? .systemYellow : .systemGreen)
        let value = NSAttributedString(
            string: level > 0.001 ? String(format: "%+.0fdB", decibels) : "-∞dB",
            attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 7, weight: .semibold),
                .foregroundColor: valueColor
            ]
        )
        value.draw(at: NSPoint(x: bounds.width - value.size().width, y: 0))

        let bar = NSRect(x: 0, y: bounds.height - 7, width: bounds.width, height: 7)
        NSColor.black.withAlphaComponent(0.7).setFill()
        NSBezierPath(roundedRect: bar, xRadius: 2, yRadius: 2).fill()

        let fraction = Self.fraction(forDecibels: decibels)
        let yellowStart = Self.fraction(forDecibels: -12)
        let redStart = Self.fraction(forDecibels: -6)
        let segments: [(start: CGFloat, end: CGFloat, color: NSColor)] = [
            (0, yellowStart, .systemGreen), (yellowStart, redStart, .systemYellow), (redStart, 1, .systemRed)
        ]
        let usable = bar.width - 2   // two 1 pt gaps
        var x = bar.minX
        for segment in segments {
            let width = usable * (segment.end - segment.start)
            let active = min(segment.end - segment.start, max(0, fraction - segment.start)) / (segment.end - segment.start)
            segment.color.withAlphaComponent(0.18).setFill()
            NSRect(x: x, y: bar.minY, width: width, height: bar.height).fill()
            if active > 0 {
                segment.color.setFill()
                NSRect(x: x, y: bar.minY, width: width * active, height: bar.height).fill()
            }
            x += width + 1
        }
    }
}

struct LevelMeterView: NSViewRepresentable {
    let meter: TrackMeter
    var isRecordArmed = false

    func makeNSView(context: Context) -> LevelMeterNSView {
        let view = LevelMeterNSView()
        view.meter = meter
        view.isRecordArmed = isRecordArmed
        return view
    }

    func updateNSView(_ view: LevelMeterNSView, context: Context) {
        view.meter = meter
        view.isRecordArmed = isRecordArmed
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: LevelMeterNSView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 100, height: LevelMeterNSView.height)
    }
}
