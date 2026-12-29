import AppKit
import SwiftUI

/// The transport bar's chat button: shows / hides the chat; a dot while
/// Claude replies. Observes only the chat.
struct ChatButtonView: View {
    @ObservedObject var chat: ChatCenter

    var body: some View {
        Button(action: { chat.toggleVisible() }) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: chat.isVisible ? "bubble.left.and.bubble.right.fill" : "bubble.left.and.bubble.right")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(chat.isVisible ? .black : .orange)
                    .frame(width: 34, height: 24)
                    .background(chat.isVisible ? Color.orange : Color.white.opacity(0.08))
                    .cornerRadius(4)
                if chat.isResponding {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 6, height: 6)
                        .offset(x: -3, y: 3)
                }
            }
        }
        .buttonStyle(PlainButtonStyle())
        .keyboardShortcut("c", modifiers: [.command, .shift])
        .help("Chat with Claude (⇧⌘C)")
    }
}

/// The chat over the right side of the main window.
struct ChatOverlayHost: View {
    @ObservedObject var chat: ChatCenter
    /// The layout this host shows the chat in (.overlay or .docked).
    var layout: ChatLayout = .overlay
    private static let widthKey = "MyDAW.chatWidth"
    private static let defaultWidth = 420.0
    @AppStorage(ChatOverlayHost.widthKey) private var width: Double = ChatOverlayHost.defaultWidth
    @State private var dragStartWidth: Double?

    /// Whether the chat laid over the main window hides the place `x` of a
    /// content `contentWidth` wide (everywhere below the transport bar).
    @MainActor
    static func covers(x: CGFloat, in contentWidth: CGFloat) -> Bool {
        let chat = ChatCenter.shared
        guard chat.isVisible, chat.layout == .overlay else { return false }
        let width = UserDefaults.standard.double(forKey: widthKey)
        return x >= contentWidth - CGFloat(width > 0 ? width : defaultWidth)
    }

    var body: some View {
        if chat.isVisible, chat.layout == layout {
            HStack(spacing: 0) {
                // Left edge: drag to resize.
                Rectangle()
                    .fill(Color.white.opacity(0.12))
                    .frame(width: 4)
                    .onHover { inside in
                        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .gesture(
                        // Global: the handle itself moves as the width changes, so a
                        // local translation would chase it.
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                let start = dragStartWidth ?? width
                                dragStartWidth = start
                                width = min(900, max(300, start - Double(value.translation.width)))
                            }
                            .onEnded { _ in dragStartWidth = nil }
                    )
                ChatPanelView(chat: chat)
            }
            .frame(width: width)
            .frame(maxHeight: .infinity)
            .shadow(color: .black.opacity(layout == .overlay ? 0.45 : 0), radius: 10, x: -2, y: 0)
            .transition(.move(edge: .trailing))
        }
    }
}

/// The chat's text size (header A− / A+, ⌘− / ⌘= / ⌘0 while the chat is open).
enum ChatFont {
    static let key = "MyDAW.chatFontSize"
    static let defaultSize = 12.0
    static let range = 9.0...24.0

    static var base: Double {
        let value = UserDefaults.standard.double(forKey: key)
        return value == 0 ? defaultSize : min(range.upperBound, max(range.lowerBound, value))
    }

    /// A size designed at the default 12 pt, scaled to the chosen size.
    static func size(_ designed: CGFloat) -> CGFloat {
        CGFloat(base) + designed - CGFloat(defaultSize)
    }
}

struct ChatPanelView: View {
    @ObservedObject var chat: ChatCenter
    @ObservedObject var control = ControlCenter.shared
    @AppStorage(ChatFont.key) private var fontSize = ChatFont.defaultSize
    @State private var showsHistory = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().background(Color.white.opacity(0.1))
            if chat.availability == .notInstalled {
                notInstalledView
            } else {
                if !control.isEnabled {
                    externalControlBanner
                }
                conversation
                Divider().background(Color.white.opacity(0.1))
                ChatInputArea(chat: chat)
                footer
            }
        }
        .background(Color(red: 0.12, green: 0.13, blue: 0.15))
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkles")
                .foregroundColor(.orange)
            Text(verbatim: "Claude")
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(.white)
            if let model = chat.model {
                Text(verbatim: model)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.white.opacity(0.5))
                    .lineLimit(1)
            }
            Spacer()
            Button(action: { setFontSize(fontSize - 1) }) {
                Text(verbatim: "A").font(.system(size: 10, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .keyboardShortcut("-", modifiers: .command)
            .disabled(fontSize <= ChatFont.range.lowerBound)
            .help("Smaller Text (⌘−)")
            Button(action: { setFontSize(fontSize + 1) }) {
                Text(verbatim: "A").font(.system(size: 14, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .keyboardShortcut("=", modifiers: .command)
            .disabled(fontSize >= ChatFont.range.upperBound)
            .help("Larger Text (⌘=)")
            Button(action: { setFontSize(ChatFont.defaultSize) }) { EmptyView() }
                .buttonStyle(.borderless)
                .keyboardShortcut("0", modifiers: .command)
                .frame(width: 0, height: 0)
                .opacity(0)
            Button(action: {
                chat.refreshHistory()
                showsHistory.toggle()
            }) {
                Image(systemName: "clock.arrow.circlepath")
            }
            .buttonStyle(.borderless)
            .help("Past Conversations")
            .popover(isPresented: $showsHistory, arrowEdge: .bottom) {
                ChatHistoryList(chat: chat) { showsHistory = false }
            }
            Menu {
                ForEach(ChatLayout.allCases, id: \.self) { layout in
                    Button(action: { chat.layout = layout }) {
                        if chat.layout == layout {
                            Label(layout.title, systemImage: "checkmark")
                        } else {
                            Text(layout.title)
                        }
                    }
                }
            } label: {
                Image(systemName: chat.layout.symbol)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Chat Layout")
            Button(action: { chat.newConversation() }) {
                Image(systemName: "square.and.pencil")
            }
            .buttonStyle(.borderless)
            .help("New Conversation")
            Button(action: { chat.isVisible = false }) {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .help("Close Chat")
        }
        .foregroundColor(.white.opacity(0.8))
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func setFontSize(_ size: Double) {
        fontSize = min(ChatFont.range.upperBound, max(ChatFont.range.lowerBound, size))
    }

    private var externalControlBanner: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.yellow)
            VStack(alignment: .leading, spacing: 6) {
                Text("External control is off, so Claude cannot operate MyDAW. You can still talk.")
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)
                Button("Turn On External Control") {
                    ControlCenter.shared.setEnabled(true)
                }
                .controlSize(.small)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.yellow.opacity(0.08))
    }

    private var notInstalledView: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Claude Code is needed")
                .font(.headline)
                .foregroundColor(.white)
            Text("The chat uses Claude Code with your Claude plan (Pro, Max, Team or Enterprise). Install Claude Code, sign in once, then press Check Again.")
                .font(.system(size: 12))
                .foregroundColor(.white.opacity(0.8))
                .fixedSize(horizontal: false, vertical: true)
            Text("In Terminal:")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.white.opacity(0.7))
            Text(verbatim: "curl -fsSL https://claude.ai/install.sh | bash\nclaude")
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(.white)
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.black.opacity(0.35))
                .cornerRadius(4)
            Text("The Claude Code extension for VS Code also works.")
                .font(.system(size: 11))
                .foregroundColor(.white.opacity(0.6))
            HStack {
                Button("Open Terminal") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"))
                }
                Button("Check Again") { chat.recheckInstallation() }
            }
            Spacer()
        }
        .padding(16)
    }

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if chat.items.isEmpty {
                        Text("Ask Claude to do something in MyDAW, for example: \"Play from bar 5 to bar 7.\"")
                            .font(.system(size: ChatFont.size(12)))
                            .foregroundColor(.white.opacity(0.45))
                            .padding(.top, 20)
                    }
                    ForEach(chat.items) { item in
                        ChatItemView(item: item, chat: chat)
                            .id(item.id)
                    }
                    if chat.isResponding {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.leading, 4)
                            .id("progress")
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(12)
            }
            .onChange(of: chat.items.count) { _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onChange(of: chat.isResponding) { _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let status = chat.mydawToolsStatus {
                Label {
                    Text(verbatim: "MyDAW: \(status)")
                } icon: {
                    Circle()
                        .fill(status == "connected" ? Color.green : Color.red)
                        .frame(width: 6, height: 6)
                }
            }
            Spacer()
            if let usage = chat.usage {
                Text(verbatim: "\(usage.window) \(Int(saturating: (usage.fraction * 100).rounded()))%")
                    .foregroundColor(usage.fraction >= 0.9 ? .red : (usage.fraction >= 0.75 ? .yellow : .white.opacity(0.5)))
                    .help("Usage of your Claude plan in this window")
            }
        }
        .font(.system(size: 10))
        .foregroundColor(.white.opacity(0.5))
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
    }
}

/// One conversation entry.
struct ChatItemView: View {
    @AppStorage(ChatFont.key) private var fontSize = ChatFont.defaultSize
    let item: ChatItem
    @ObservedObject var chat: ChatCenter

    var body: some View {
        switch item.kind {
        case .user(let text):
            HStack {
                Spacer(minLength: 40)
                Text(verbatim: text)
                    .font(.system(size: ChatFont.size(12)))
                    .foregroundColor(.white)
                    .textSelection(.enabled)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Color.orange.opacity(0.22))
                    .cornerRadius(8)
            }
        case .assistant(let text):
            Text(Self.markdown(text))
                .font(.system(size: ChatFont.size(12)))
                .foregroundColor(.white.opacity(0.92))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .thinking(let text):
            DisclosureGroup {
                Text(verbatim: text)
                    .font(.system(size: ChatFont.size(11)))
                    .foregroundColor(.white.opacity(0.55))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                Text("Thinking")
                    .font(.system(size: ChatFont.size(11), weight: .semibold))
                    .foregroundColor(.white.opacity(0.5))
            }
        case .tool(let call):
            ToolCallView(call: call)
        case .permission(let request):
            PermissionView(request: request, chat: chat)
        case .notice(let text, let isError):
            Text(verbatim: text)
                .font(.system(size: ChatFont.size(11)))
                .foregroundColor(isError ? .red.opacity(0.9) : .white.opacity(0.55))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Inline Markdown (bold, code, links); line breaks kept.
    static func markdown(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}

/// "MyDAW: transport_play" for mcp__mydaw__transport_play, and the input in brief.
enum ToolDisplay {
    static func name(_ raw: String) -> (title: String, isMyDAW: Bool) {
        if raw.hasPrefix("mcp__mydaw__") {
            return (String(raw.dropFirst("mcp__mydaw__".count)), true)
        }
        if raw.hasPrefix("mcp__") {
            let parts = raw.split(separator: "_", omittingEmptySubsequences: true)
            return (parts.dropFirst().joined(separator: "_"), false)
        }
        return (raw, false)
    }

    static func summary(_ input: [String: Any]) -> String {
        if let command = input["command"] as? String { return command }
        if let path = input["file_path"] as? String { return path }
        guard !input.isEmpty, JSONSerialization.isValidJSONObject(input),
              let data = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys, .withoutEscapingSlashes]) else { return "" }
        let text = String(decoding: data, as: UTF8.self)
        return text.count > 120 ? String(text.prefix(120)) + "…" : text
    }

    static func pretty(_ input: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(input),
              let data = try? JSONSerialization.data(withJSONObject: input, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

struct ToolCallView: View {
    @AppStorage(ChatFont.key) private var fontSize = ChatFont.defaultSize
    let call: ChatItem.ToolCall
    @State private var isExpanded = false

    var body: some View {
        let display = ToolDisplay.name(call.name)
        VStack(alignment: .leading, spacing: 4) {
            Button(action: { isExpanded.toggle() }) {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: ChatFont.size(9), weight: .bold))
                    Image(systemName: display.isMyDAW ? "pianokeys" : "wrench.and.screwdriver")
                        .foregroundColor(display.isMyDAW ? .orange : .cyan)
                    Text(verbatim: display.title)
                        .fontWeight(.semibold)
                    Text(verbatim: ToolDisplay.summary(call.input))
                        .foregroundColor(.white.opacity(0.5))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                    if call.result == nil {
                        ProgressView().controlSize(.mini)
                    } else if call.isError {
                        Image(systemName: "xmark.circle.fill").foregroundColor(.red)
                    } else {
                        Image(systemName: "checkmark.circle.fill").foregroundColor(.green.opacity(0.8))
                    }
                }
                .font(.system(size: ChatFont.size(11), design: .monospaced))
                .foregroundColor(.white.opacity(0.85))
                .contentShape(Rectangle())
            }
            .buttonStyle(PlainButtonStyle())
            if isExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: ToolDisplay.pretty(call.input))
                    if let result = call.result {
                        Divider().background(Color.white.opacity(0.1))
                        Text(verbatim: result.count > 6000 ? String(result.prefix(6000)) + "\n…" : result)
                            .foregroundColor(call.isError ? .red.opacity(0.9) : .white.opacity(0.75))
                    }
                }
                .font(.system(size: ChatFont.size(10), design: .monospaced))
                .foregroundColor(.white.opacity(0.7))
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.black.opacity(0.3))
                .cornerRadius(4)
            }
        }
        .padding(.vertical, 2)
    }
}

struct PermissionView: View {
    @AppStorage(ChatFont.key) private var fontSize = ChatFont.defaultSize
    let request: ChatItem.PermissionRequest
    @ObservedObject var chat: ChatCenter

    var body: some View {
        let display = ToolDisplay.name(request.toolName)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "hand.raised.fill").foregroundColor(.yellow)
                Text("Claude wants to use \(display.isMyDAW ? "MyDAW: " + display.title : display.title)")
                    .font(.system(size: ChatFont.size(12), weight: .semibold))
                    .foregroundColor(.white)
            }
            if !request.description.isEmpty {
                Text(verbatim: request.description)
                    .font(.system(size: ChatFont.size(11)))
                    .foregroundColor(.white.opacity(0.7))
            }
            Text(verbatim: ToolDisplay.summary(request.input))
                .font(.system(size: ChatFont.size(10), design: .monospaced))
                .foregroundColor(.white.opacity(0.75))
                .textSelection(.enabled)
                .lineLimit(6)
            switch request.state {
            case .pending:
                HStack(spacing: 8) {
                    Button("Allow") { chat.answer(request.requestID, allow: true) }
                    if !request.suggestions.isEmpty {
                        Button("Always Allow in This Conversation") {
                            chat.answer(request.requestID, allow: true, always: true)
                        }
                    }
                    Button("Deny") { chat.answer(request.requestID, allow: false) }
                }
                .controlSize(.small)
            case .allowed:
                Text("Allowed").font(.system(size: ChatFont.size(10))).foregroundColor(.green)
            case .allowedAlways:
                Text("Always allowed in this conversation").font(.system(size: ChatFont.size(10))).foregroundColor(.green)
            case .denied:
                Text("Denied").font(.system(size: ChatFont.size(10))).foregroundColor(.red)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.yellow.opacity(0.08))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.yellow.opacity(0.35), lineWidth: 1))
        .cornerRadius(6)
    }
}

/// The input field and the send / stop button.
struct ChatInputArea: View {
    @AppStorage(ChatFont.key) private var fontSize = ChatFont.defaultSize
    @ObservedObject var chat: ChatCenter

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            ZStack(alignment: .topLeading) {
                ChatTextView(text: $chat.draft, focus: chat.focus, fontSize: ChatFont.size(12)) {
                    chat.sendDraft()
                }
                if chat.draft.isEmpty {
                    Text("Message Claude (Enter to send, Shift+Enter for a new line)")
                        .font(.system(size: ChatFont.size(12)))
                        .foregroundColor(.white.opacity(0.35))
                        .padding(.leading, 5)
                        .padding(.top, 1)
                        .allowsHitTesting(false)
                }
            }
            .frame(height: 64)
            .padding(6)
            .background(Color.black.opacity(0.3))
            .cornerRadius(6)
            // The margin around the text: a click there focuses it too.
            .contentShape(Rectangle())
            .onTapGesture { chat.focus.focusInput() }

            if chat.isResponding {
                Button(action: { chat.interrupt() }) {
                    Image(systemName: "stop.fill")
                        .frame(width: 28, height: 28)
                        .background(Color.red.opacity(0.8))
                        .cornerRadius(6)
                }
                .buttonStyle(PlainButtonStyle())
                .help("Stop")
            } else {
                Button(action: { chat.sendDraft() }) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: ChatFont.size(13), weight: .bold))
                        .foregroundColor(.black)
                        .frame(width: 28, height: 28)
                        .background(chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Color.white.opacity(0.25) : Color.orange)
                        .cornerRadius(6)
                }
                .buttonStyle(PlainButtonStyle())
                .help("Send")
            }
        }
        .padding(10)
    }
}

/// A plain multi-line text view: Enter sends, Shift+Enter (or Option+Enter)
/// makes a new line. Reports its focus so Space types instead of playing.
struct ChatTextView: NSViewRepresentable {
    @Binding var text: String
    let focus: ChatInputFocus
    let fontSize: CGFloat
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = ChatInputScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        let textView = ChatNSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 60))
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.containerSize = NSSize(width: 200, height: CGFloat.greatestFiniteMagnitude)
        textView.coordinator = context.coordinator
        textView.isRichText = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.font = .systemFont(ofSize: fontSize)
        textView.textColor = .white
        textView.insertionPointColor = .white
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.delegate = context.coordinator
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = []
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 2
        textView.textContainerInset = NSSize(width: 0, height: 1)
        scrollView.documentView = textView
        context.coordinator.textView = textView
        focus.textView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        if let textView = context.coordinator.textView {
            if focus.textView !== textView { focus.textView = textView }
            if textView.string != text { textView.string = text }
            if textView.font?.pointSize != fontSize { textView.font = .systemFont(ofSize: fontSize) }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ChatTextView
        weak var textView: NSTextView?

        init(_ parent: ChatTextView) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            parent.text = textView.string
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if selector == #selector(NSResponder.insertNewline(_:)) {
                let flags = NSApp.currentEvent?.modifierFlags ?? []
                if flags.contains(.shift) || flags.contains(.option) {
                    textView.insertNewlineIgnoringFieldEditor(nil)
                } else {
                    parent.onSubmit()
                }
                return true
            }
            return false
        }

        @MainActor
        func setFocused(_ focused: Bool) {
            if parent.focus.isFocused != focused { parent.focus.isFocused = focused }
        }
    }
}

/// Keeps the text view exactly as wide as the visible area, so long lines
/// wrap. (Autoresizing kept the first 200-pt width plus deltas, so text ran
/// past the right edge instead of wrapping.) It is also at least as tall as
/// the box: a click below the last line used to land on the clip view,
/// which MyDAW's click handling took as a click outside the text and so
/// took the keyboard away (⌘V then pasted clips, not text).
final class ChatInputScrollView: NSScrollView {
    override func tile() {
        super.tile()
        guard let textView = documentView as? NSTextView else { return }
        let size = contentSize
        guard size.width > 0 else { return }
        let widthChanged = abs(textView.frame.width - size.width) > 0.5
        let heightChanged = abs(textView.minSize.height - size.height) > 0.5
        guard widthChanged || heightChanged else { return }
        textView.minSize = NSSize(width: 0, height: size.height)
        textView.setFrameSize(NSSize(width: size.width, height: max(textView.frame.height, size.height)))
        textView.textContainer?.containerSize = NSSize(width: size.width, height: CGFloat.greatestFiniteMagnitude)
        textView.sizeToFit()
    }
}

final class ChatNSTextView: NSTextView {
    weak var coordinator: ChatTextView.Coordinator?

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        // In the floating window the main window's Space shortcut is not
        // affected (it only fires while the main window is key).
        if accepted, window?.identifier != AudioEngineManager.pluginWindowIdentifier {
            onMainThread { self.coordinator?.setFocused(true) }
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted { onMainThread { self.coordinator?.setFocused(false) } }
        return accepted
    }
}

/// The header's list of past conversations: open one to read or continue it.
struct ChatHistoryList: View {
    @ObservedObject var chat: ChatCenter
    let close: () -> Void

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Past Conversations")
                .font(.system(size: 12, weight: .bold))
                .padding(10)
            Divider()
            if chat.history.isEmpty {
                Text("No past conversations yet.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .padding(12)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(chat.history) { entry in
                            row(entry)
                            Divider()
                        }
                    }
                }
                .frame(maxHeight: 420)
            }
        }
        .frame(width: 340)
    }

    private func row(_ entry: ChatConversationSummary) -> some View {
        let isCurrent = entry.id == chat.conversationID
        return HStack(alignment: .top, spacing: 8) {
            Button(action: {
                chat.openConversation(entry.id)
                close()
            }) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: entry.title)
                        .font(.system(size: 12, weight: isCurrent ? .bold : .regular))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text(verbatim: "\(Self.dateFormatter.string(from: entry.updated))  ·  \(URL(fileURLWithPath: entry.directory).lastPathComponent)")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(chat.isResponding)
            Button(action: { chat.deleteConversation(entry.id) }) {
                Image(systemName: "trash")
                    .font(.system(size: 10))
            }
            .buttonStyle(.borderless)
            .disabled(isCurrent && chat.isResponding)
            .help("Delete from History")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(isCurrent ? Color.accentColor.opacity(0.12) : Color.clear)
    }
}
