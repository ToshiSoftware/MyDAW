import AppKit
import SwiftUI

/// The tempo track's row under the ruler: the tempo as a line with a dot
/// where it changes, and the time signatures above it. Laid out as the chord
/// track's row.
struct TempoTrackLane: View {
    static let height: CGFloat = 58

    @ObservedObject var scroll: TimelineScrollPosition
    let projectState: ProjectState
    let clock: TransportClock
    let playheadColor: Color
    let timelineWidth: CGFloat
    let laneWidth: CGFloat
    /// Values the drawing depends on, passed so the lane redraws with them.
    let pixelsPerSecond: CGFloat
    let tempoMap: TempoMap
    let snapToGrid: Bool

    var body: some View {
        let height = Self.height
        let offset = scroll.trackOffset ?? CGFloat(scroll.time) * pixelsPerSecond
        HStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "metronome")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(Color(nsColor: TempoLaneCanvas.lineColor))
                Text("TEMPO")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.white.opacity(0.85))
                Spacer()
            }
            .padding(.horizontal, 10)
            .frame(width: ArrangerLayout.headerColumnWidth, height: height, alignment: .leading)
            .background(Color(red: 0.15, green: 0.16, blue: 0.18))
            .background(LaneMenuMonitor { _ in
                let menu = NSMenu()
                TempoLaneCanvas.addCommonItems(to: menu, projectState)
                return menu
            })
            .help("Tempo track: double-click the lane to add a tempo change, drag its dot to move it, right-click for more.")
            .zIndex(1)

            ZStack(alignment: .topLeading) {
                TempoLaneCanvasView(
                    projectState: projectState,
                    scrollOffset: offset,
                    pixelsPerSecond: pixelsPerSecond,
                    tempoMap: tempoMap
                )
                .frame(width: laneWidth, height: height)

                PlayheadLine(clock: clock, color: playheadColor, pixelsPerSecond: pixelsPerSecond, height: height)
                    .frame(width: timelineWidth, height: height, alignment: .topLeading)
                    .offset(x: -offset)
                    .frame(width: laneWidth, height: height, alignment: .leading)
                    .clipped()
                    .allowsHitTesting(false)
            }
            .frame(width: laneWidth, height: height, alignment: .leading)
            .clipped()
        }
        .frame(height: height)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.white.opacity(0.18)).frame(height: 1).allowsHitTesting(false)
        }
    }
}

private struct TempoLaneCanvasView: NSViewRepresentable {
    let projectState: ProjectState
    let scrollOffset: CGFloat
    let pixelsPerSecond: CGFloat
    let tempoMap: TempoMap

    func makeNSView(context: Context) -> TempoLaneCanvas { TempoLaneCanvas() }

    func updateNSView(_ view: TempoLaneCanvas, context: Context) {
        view.projectState = projectState
        view.scrollOffset = scrollOffset
        view.pixelsPerSecond = pixelsPerSecond
        view.tempoMap = tempoMap
        view.needsDisplay = true
    }
}

/// Draws the tempo line and the time signatures, and handles the mouse:
/// double-click adds a tempo change or edits one, a drag moves a dot (the
/// song follows on release), right-click for a menu.
final class TempoLaneCanvas: NSView {
    static let lineColor = NSColor(red: 0.98, green: 0.62, blue: 0.24, alpha: 1)
    private static let meterHeight: CGFloat = 16
    private static let hitRadius: CGFloat = 7

    weak var projectState: ProjectState?
    var scrollOffset: CGFloat = 0
    var pixelsPerSecond: CGFloat = 80
    var tempoMap = TempoMap()

    private struct Drag {
        let index: Int
        let start: NSPoint
        let map: TempoMap
        let range: ClosedRange<Double>
        /// The map if released now; the row alone shows it.
        var preview: TempoMap
        var changed = false
    }
    private var drag: Drag?

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: Geometry

    private func x(ofTick tick: Int) -> CGFloat {
        CGFloat(tempoMap.seconds(atTick: tick)) * pixelsPerSecond - scrollOffset
    }

    private func tick(atX x: CGFloat) -> Double {
        max(0, tempoMap.ticks(atSeconds: Double((x + scrollOffset) / pixelsPerSecond)))
    }

    /// The tempos the row's height spans: at least 40 BPM, so a small change
    /// looks small.
    private func shownRange(_ map: TempoMap) -> ClosedRange<Double> {
        let low = map.tempos.map(\.bpm).min() ?? 120
        let high = map.tempos.map(\.bpm).max() ?? 120
        let spare = max(6, (40 - (high - low)) / 2)
        return (low - spare)...(high + spare)
    }

    private func y(ofBPM bpm: Double, in range: ClosedRange<Double>) -> CGFloat {
        let top = Self.meterHeight + 12
        let bottom = bounds.height - 7
        return bottom - CGFloat((bpm - range.lowerBound) / (range.upperBound - range.lowerBound)) * (bottom - top)
    }

    private func tempoIndex(at point: NSPoint) -> Int? {
        let range = shownRange(tempoMap)
        return tempoMap.tempos.indices.last { index in
            let tempo = tempoMap.tempos[index]
            return abs(x(ofTick: tempo.tick) - point.x) <= Self.hitRadius
                && abs(y(ofBPM: tempo.bpm, in: range) - point.y) <= Self.hitRadius + 2
        }
    }

    private func meterRect(_ change: MeterChange) -> NSRect {
        NSRect(x: x(ofTick: tempoMap.bar(change.bar).startTick), y: 1, width: 34, height: Self.meterHeight - 2)
    }

    private func meterChange(at point: NSPoint) -> MeterChange? {
        tempoMap.meters.last { meterRect($0).contains(point) }
    }

    /// Where a new tempo goes: the beat nearest to `x` while snapping.
    private func newTempoTick(atX x: CGFloat) -> Int {
        let tick = tick(atX: x)
        return projectState?.snapToGrid ?? true ? tempoMap.nearestBeat(toTick: tick) : Int(saturating: tick.rounded())
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        NSColor(red: 0.10, green: 0.10, blue: 0.13, alpha: 1).setFill()
        bounds.fill()
        guard pixelsPerSecond > 0 else { return }

        // Bar lines, none closer together than 4 points.
        NSColor.white.withAlphaComponent(0.08).setFill()
        var bar = tempoMap.bar(atTick: Int(saturating: tick(atX: 0)))
        var lastX = -CGFloat.infinity
        while true {
            let lineX = x(ofTick: bar.startTick)
            if lineX > bounds.maxX { break }
            if lineX >= 0, lineX - lastX >= 4 {
                NSRect(x: lineX, y: 0, width: 1, height: bounds.height).fill()
                lastX = lineX
            }
            bar = tempoMap.bar(bar.index + 1)
        }

        // The line. Its x are the song's as it plays now, also while a dot is
        // dragged: the song moves on release.
        let shown = drag?.preview ?? tempoMap
        let range = drag?.range ?? shownRange(shown)
        let line = NSBezierPath()
        for (index, tempo) in shown.tempos.enumerated() {
            let startX = x(ofTick: tempo.tick)
            let next = index + 1 < shown.tempos.count ? shown.tempos[index + 1] : nil
            let endX = next.map { x(ofTick: $0.tick) } ?? max(startX, bounds.maxX)
            let start = NSPoint(x: startX, y: y(ofBPM: tempo.bpm, in: range))
            if index == 0 { line.move(to: start) } else { line.line(to: start) }
            guard let next, tempo.isGradual else {
                line.line(to: NSPoint(x: endX, y: start.y))
                continue
            }
            // Straight over the beats is a curve over time.
            var pointX = max(startX, 0)
            while pointX < min(endX, bounds.maxX) {
                line.line(to: NSPoint(x: pointX, y: y(ofBPM: shown.bpm(atTick: tick(atX: pointX)), in: range)))
                pointX += 4
            }
            line.line(to: NSPoint(x: endX, y: y(ofBPM: next.bpm, in: range)))
        }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: bounds).addClip()
        Self.lineColor.setStroke()
        line.lineWidth = 1.5
        line.stroke()

        let font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        var labelEnd = -CGFloat.infinity
        for (index, tempo) in shown.tempos.enumerated() {
            let center = NSPoint(x: x(ofTick: tempo.tick), y: y(ofBPM: tempo.bpm, in: range))
            guard center.x >= -60, center.x <= bounds.maxX + 10 else { continue }
            let dot = NSBezierPath(ovalIn: NSRect(x: center.x - 4, y: center.y - 4, width: 8, height: 8))
            (drag?.index == index ? NSColor.white : Self.lineColor).setFill()
            dot.fill()
            let labelX = center.x + 6
            guard labelX > labelEnd || drag?.index == index else { continue }
            let text = NSAttributedString(string: ProjectState.tempoText(tempo.bpm),
                                          attributes: [.font: font, .foregroundColor: NSColor.white.withAlphaComponent(0.9)])
            text.draw(at: NSPoint(x: labelX, y: center.y - 14))
            labelEnd = labelX + text.size().width + 3
        }

        // Time signatures.
        for change in tempoMap.meters {
            let box = meterRect(change)
            guard box.maxX >= 0, box.minX <= bounds.maxX else { continue }
            NSColor(white: 0.30, alpha: 1).setFill()
            NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3).fill()
            let text = NSAttributedString(string: change.meter.text,
                                          attributes: [.font: font, .foregroundColor: NSColor.white])
            text.draw(at: NSPoint(x: box.midX - text.size().width / 2, y: box.midY - text.size().height / 2))
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        guard let projectState else { return }
        let point = convert(event.locationInWindow, from: nil)
        let hit = tempoIndex(at: point)
        if event.clickCount == 2 {
            drag = nil
            if let change = meterChange(at: point) {
                projectState.askMeter(atBar: change.bar, isNew: false)
            } else if let hit {
                projectState.askTempo(atTick: tempoMap.tempos[hit].tick, isNew: false)
            } else {
                let tick = newTempoTick(atX: point.x)
                projectState.askTempo(atTick: tick, isNew: !tempoMap.tempos.contains { $0.tick == tick })
            }
            return
        }
        guard let hit, projectState.canEditTempoMap else { return }
        drag = Drag(index: hit, start: point, map: tempoMap, range: shownRange(tempoMap), preview: tempoMap)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard var drag, let projectState else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard drag.changed || hypot(point.x - drag.start.x, point.y - drag.start.y) >= 3 else { return }
        drag.changed = true
        let original = drag.map.tempos[drag.index]
        let perPoint = (drag.range.upperBound - drag.range.lowerBound) / Double(bounds.height - 7 - Self.meterHeight - 12)
        let fine = event.modifierFlags.contains(.option)
        let step = fine ? 0.1 : 1.0
        let raw = original.bpm + Double(drag.start.y - point.y) * perPoint * (fine ? 0.1 : 1)
        // Sideways only when meant: a small slip keeps the place.
        let moves = abs(point.x - drag.start.x) >= 6 || drag.preview.tempos[drag.index].tick != original.tick
        let tick = moves ? newTempoTick(atX: x(ofTick: original.tick) + point.x - drag.start.x) : original.tick
        let bpm = abs(point.y - drag.start.y) < 3 ? original.bpm : (raw / step).rounded() * step
        drag.preview = projectState.movedTempo(index: drag.index, toTick: tick, bpm: bpm, in: drag.map)
        self.drag = drag
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let drag else { return }
        self.drag = nil
        needsDisplay = true
        if drag.changed { projectState?.changeTempoMap(to: drag.preview) }
    }

    // MARK: Menu

    @MainActor
    static func addCommonItems(to menu: NSMenu, _ projectState: ProjectState) {
        let follows = projectState.audioFollowsTempo ?? false
        let audio = NSMenuItem(title: String(localized: "Audio Clips When the Tempo Changes"), action: nil, keyEquivalent: "")
        let choices = NSMenu()
        let stay = ClosureMenuItem(String(localized: "Stay in Place"), symbol: nil, enabled: true) { projectState.audioFollowsTempo = false }
        stay.state = follows ? .off : .on
        let move = ClosureMenuItem(String(localized: "Move with the Bars"), symbol: nil, enabled: true) { projectState.audioFollowsTempo = true }
        move.state = follows ? .on : .off
        choices.addItem(stay)
        choices.addItem(move)
        audio.submenu = choices
        menu.addItem(audio)
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(String(localized: "Hide Tempo Track"), symbol: "eye.slash", enabled: true) {
            projectState.showsTempoTrack = false
        })
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let projectState else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        let map = tempoMap
        let canEdit = projectState.canEditTempoMap
        let menu = NSMenu()
        menu.autoenablesItems = false
        if let change = meterChange(at: point) {
            menu.addItem(ClosureMenuItem(String(localized: "Change Time Signature…"), symbol: "pencil", enabled: canEdit) {
                projectState.askMeter(atBar: change.bar, isNew: false)
            })
            menu.addItem(ClosureMenuItem(String(localized: "Delete Time Signature Change"), symbol: "trash", enabled: canEdit && change.bar > 0) {
                projectState.deleteMeter(atBar: change.bar)
            })
        } else if let index = tempoIndex(at: point) {
            let tempo = map.tempos[index]
            menu.addItem(ClosureMenuItem(String(localized: "Change Tempo…"), symbol: "pencil", enabled: canEdit) {
                projectState.askTempo(atTick: tempo.tick, isNew: false)
            })
            menu.addItem(Self.gradualItem(for: index, in: map, projectState, canEdit: canEdit))
            menu.addItem(ClosureMenuItem(String(localized: "Delete Tempo Change"), symbol: "trash", enabled: canEdit && index > 0) {
                projectState.deleteTempo(atTick: tempo.tick)
            })
        } else {
            let tick = newTempoTick(atX: point.x)
            let bar = map.bar(atTick: Int(saturating: self.tick(atX: point.x)))
            let isTaken = map.tempos.contains { $0.tick == tick }
            menu.addItem(ClosureMenuItem(String(localized: "Add Tempo Change…"), symbol: "plus", enabled: canEdit && !isTaken) {
                projectState.askTempo(atTick: tick, isNew: true)
            })
            let hasMeter = map.meters.contains { $0.bar == bar.index }
            menu.addItem(ClosureMenuItem(String(localized: "Add Time Signature Change…"), symbol: "plus", enabled: canEdit && !hasMeter) {
                projectState.askMeter(atBar: bar.index, isNew: true)
            })
            let section = map.tempoPoint(atTick: Int(saturating: self.tick(atX: point.x)))
            if let index = map.tempos.firstIndex(of: section) {
                menu.addItem(Self.gradualItem(for: index, in: map, projectState, canEdit: canEdit))
            }
        }
        menu.addItem(.separator())
        Self.addCommonItems(to: menu, projectState)
        return menu
    }

    /// Whether the tempo moves gradually to the next change.
    private static func gradualItem(for index: Int, in map: TempoMap, _ projectState: ProjectState, canEdit: Bool) -> NSMenuItem {
        let tempo = map.tempos[index]
        let hasNext = index + 1 < map.tempos.count
        let item = ClosureMenuItem(String(localized: "Change Gradually to the Next Tempo"), symbol: nil, enabled: canEdit && hasNext) {
            projectState.setTempo(tempo.bpm, atTick: tempo.tick, isGradual: !tempo.isGradual)
        }
        item.state = tempo.isGradual && hasNext ? .on : .off
        return item
    }
}
