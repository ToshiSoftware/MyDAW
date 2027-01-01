import SwiftUI
import AppKit

/// The Change Pitch window. It leaves the main window usable, to play the
/// clips between one try and the next.
@MainActor
final class ClipPitchWindow: NSObject, NSWindowDelegate {
    static let shared = ClipPitchWindow()
    private(set) var window: NSWindow?
    private weak var projectState: ProjectState?

    func show(_ editor: ClipPitchEditor, for projectState: ProjectState) {
        self.projectState = projectState
        let content = NSHostingView(rootView: ClipPitchView(
            editor: editor, projectState: projectState, close: { [weak projectState] in projectState?.closeClipPitch() }))
        let window = self.window ?? makeWindow()
        window.contentView = content
        window.setContentSize(content.fittingSize)
        window.makeKeyAndOrderFront(nil)
        leaveFields()
    }

    func close() {
        window?.orderOut(nil)
        window?.contentView = nil
    }

    /// Space plays only while no number is being typed.
    func leaveFields() {
        DispatchQueue.main.async { [weak self] in self?.window?.makeFirstResponder(nil) }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        projectState?.closeClipPitch()
        return false
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 260),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = String(localized: "Change Pitch")
        window.isReleasedWhenClosed = false
        window.delegate = self
        // As plug-in windows: Space runs the transport, above the main window.
        window.identifier = AudioEngineManager.pluginWindowIdentifier
        window.level = NSApp.isActive ? .floating : .normal
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.center()
        window.setFrameAutosaveName("MyDAWClipPitchWindow")
        self.window = window
        return window
    }
}

struct ClipPitchView: View {
    @ObservedObject var editor: ClipPitchEditor
    /// Recording starts and stops while the window is open.
    @ObservedObject var projectState: ProjectState
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Changes the pitch of the clips without changing their length. The recording itself is not changed.")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 10) {
                row("Semitones", $editor.semitones, in: ClipPitchEditor.semitoneRange)
                row("Cents", $editor.cents, in: ClipPitchEditor.centRange)
            }
            HStack {
                Toggle(sources: formantSources, isOn: \.self) { Text("Keep Formants").font(.system(size: 12)) }
                    .help("Keeps the character of a voice when its pitch changes. Meant for vocals; leave it off for drums and chords.")
                Spacer()
                Button("Reset to 0") {
                    editor.resetToZero()
                    apply()
                }
            }
            // One line in any case, so the window keeps its size.
            Text(editor.presentPitch.map { String(localized: "Present pitch: \($0) cents (A = 440 Hz)") } ?? " ")
                .font(.system(size: 12).monospacedDigit())
            HStack {
                Text("Clips: \(editor.clipCount)")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                Spacer()
                Button("Close", action: close).keyboardShortcut(.cancelAction)
                Button("Apply", action: apply)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!projectState.canChangeClipPitch || !projectState.changesClipPitch(editor))
            }
        }
        .padding(16)
        .frame(width: 440)
    }

    private func apply() {
        projectState.applyClipPitch()
        ClipPitchWindow.shared.leaveFields()
    }

    private func row(_ name: LocalizedStringKey, _ value: Binding<Int?>, in range: ClosedRange<Int>) -> some View {
        GridRow {
            Text(name).font(.system(size: 12))
            Slider(value: Binding { Double(value.wrappedValue ?? 0) } set: { value.wrappedValue = Int($0.rounded()) },
                   in: Double(range.lowerBound)...Double(range.upperBound)) { isDragging in
                // Letting go applies the value. Not from within the slider's
                // own mouse tracking: a long conversion shows a window.
                if !isDragging { DispatchQueue.main.async { apply() } }
            }
            NumberField(value: value, range: range, onSubmit: apply)
        }
    }

    /// Two that differ show the mixed state.
    private var formantSources: Binding<[Bool]> {
        Binding {
            editor.keepsFormants.map { [$0, $0] } ?? [true, false]
        } set: { values in
            // Set one after the other: the first alone changes nothing yet
            // from the mixed state.
            if let keeps = editor.keepsFormants {
                editor.keepsFormants = values.first { $0 != keeps } ?? keeps
            } else {
                editor.keepsFormants = true
            }
            // Once both are set; the second time nothing is left to change.
            DispatchQueue.main.async { apply() }
        }
    }
}

/// A whole number with its sign; empty for nil.
private struct NumberField: View {
    @Binding var value: Int?
    let range: ClosedRange<Int>
    let onSubmit: () -> Void
    @State private var text = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField("", text: $text)
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing)
            .font(.system(size: 12).monospacedDigit())
            .frame(width: 56)
            .focused($isFocused)
            .onAppear { text = Self.format(value) }
            .onChange(of: text) { text in
                // Each change counts at once, so Apply takes what is shown.
                guard isFocused, let number = Self.number(text) else { return }
                value = min(range.upperBound, max(range.lowerBound, number))
            }
            .onChange(of: value) { value in
                if !isFocused { text = Self.format(value) }
            }
            .onChange(of: isFocused) { isFocused in
                if !isFocused { text = Self.format(value) }
            }
            .onSubmit(onSubmit)
    }

    private static func format(_ value: Int?) -> String {
        value.map { $0 > 0 ? "+\($0)" : $0 < 0 ? "−\(-$0)" : "0" } ?? ""
    }

    /// Also from a Japanese input method: full-width digits and signs.
    static func number(_ text: String) -> Int? {
        let plain = (text.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? text)
            .replacingOccurrences(of: "−", with: "-")
            .replacingOccurrences(of: "ー", with: "-")
            .replacingOccurrences(of: "ｰ", with: "-")
            .trimmingCharacters(in: .whitespaces)
        return Int(plain)
    }
}
