# MyDAW Built-in Chat (Claude) Design

Written: 2026-12-19　Status: **Final (2026-12-19)**　Related: [AI_CONTROL_PLAN_en.md](AI_CONTROL_PLAN_en.md) (external command control)

## 1. Purpose

Talk to Claude inside MyDAW's window and have it operate MyDAW from there. The conversation and behavior are the same as Claude Code in VS Code (same account, settings, tools and permission prompts).

## 2. Requirements (from the user)

1. A "Chat" button at the top-right corner of the window.
2. Pressing it shows the chat over MyDAW's window (overlay).
3. Besides the overlay, the chat can be fixed (§4.2).
4. It behaves as Claude Code does in VS Code.

## 3. How it works

```
 MyDAW chat view (SwiftUI)
        │  stdin / stdout (stream-json, one message per line)
        ▼
 claude (the Claude Code CLI the user installed) ── Anthropic's servers
        │  MCP (stdio)
        ▼
 mydaw-mcp (this MyDAW.app's Helpers) ── socket ── MyDAW (external-control commands)
```

- MyDAW runs the Claude Code CLI as a child process in headless mode:
  `claude -p --input-format stream-json --output-format stream-json --verbose --include-partial-messages --permission-prompts host --mcp-config <mydaw config>`
  - In: the user's messages, answers to permission prompts, interrupts (JSON lines).
  - Out: reply text (as it streams), tool calls and results, permission requests, the end of a turn (tokens, cost).
- The VS Code extension runs the same CLI, so the login (Claude subscription or API key), `~/.claude` settings, CLAUDE.md, memory, other MCP servers and skills all apply unchanged.
- MyDAW is operated through the external-control MCP (AI_CONTROL_PLAN). The chat gets no separate way in: the same commands behave the same from the chat and from Claude Code in a terminal.

### 3.1 Claude Code is not bundled

Claude Code cannot be redistributed, so MyDAW does not ship it. The user's installation is found (as for the copied registration command: the shell's usual places, then the newest copy inside a VS Code / Cursor extension). When it is missing or not signed in, the chat shows how to install it and sign in. The public release behaves the same (the feature is for people who use Claude Code).

### 3.2 Working folder and connection to MyDAW

- The working folder (where Claude reads and writes files) is the open project's folder; without a project, `~/Documents/MyDAW`. Placing a WAV made elsewhere in the project folder and pasting it works as is.
- The `mydaw` MCP server is given with `--mcp-config`, pointing at the `mydaw-mcp` inside this MyDAW.app (so the chat reaches this MyDAW even if the user's registration points at another copy).
- The chat needs external control on. When it is off, the chat shows a "Turn on external control" button (turned on only when the user presses it).
- An appended instruction (`--append-system-prompt`) tells Claude it runs in MyDAW's chat, the open project's name, and to read `mydaw_describe` first.

## 4. Screen

### 4.1 Chat button

A "Chat" button (speech-bubble icon) at the right end of the transport bar shows / hides the chat. Shortcut ⌘⇧C (tentative). While Claude is replying, the button shows a small dot.

### 4.2 Forms

| Form | Contents |
|---|---|
| Overlay (default) | Over the right side of the main window, above the arranger and mixer. Width adjustable by dragging. Opaque. Clicking outside does not close it (to keep talking while working). Closed by the chat button, the close button or Esc |
| Side panel | A column at the right of the main window; the arranger and mixer get narrower. Width by dragging (shared with the overlay) |
| Window (fixed) | A separate window (decided 2026-12-19); can sit on another monitor or beside MyDAW. Position and size remembered. Kept in front while MyDAW is active, like plug-in windows |

The form is switched with a button at the top of the chat; the last form and width are remembered.

### 4.3 Chat contents (same as VS Code)

| Item | Contents |
|---|---|
| Conversation | Replies appear as they arrive (Markdown, code blocks, tables). Thinking is collapsed |
| Tool calls | One-line summary (e.g. `transport_play from 5:1:0`); expands to arguments and result. MyDAW operations marked with MyDAW's icon |
| Permission prompts | When Claude asks before using a tool: "Allow", "Always allow in this conversation", "Deny" in the conversation. A reason can be given when denying |
| Input | Multi-line (Enter sends, Shift+Enter new line). Dropping files (WAV, MIDI, etc.) inserts their paths |
| Interrupt | While replying, the send button becomes "Stop" |
| Conversations | New conversation, reopen past ones (`--resume`; listed per project). The conversation ID is remembered per project |
| Status | Model, tokens and cost (with an API key), connection state |
| Text size | Header "A" / "A" make it smaller / larger (9–24 pt, default 12 pt); ⌘− / ⌘= / ⌘0 (reset) while the chat is shown. Applies to the conversation, tools, permission prompts and the input; remembered |
| Permission mode | Same choices as VS Code (ask / auto-accept edits / plan only). Default: ask |

Not possible as in VS Code: passing an editor selection, viewing file diffs in an editor (diffs appear as text in the conversation).

## 5. Implementation notes

1. **Process**: `ClaudeSession` (@MainActor) starts the CLI, handles its input/output and ending. Reading happens on another thread; lines are parsed and handed to the main thread. Reply text is applied in batches (at most 20 times a second) so clicks stay responsive (click latency was improved in 2026-11).
2. **What redraws**: chat state lives in its own ObservableObject so the arranger and mixer are not redrawn.
3. **Key capture**: while typing in the input, MyDAW's shortcuts (Space to play, R, ⌘Z, etc.) do not fire.
4. **Ending**: the CLI is stopped when MyDAW quits (before `_exit`: interrupt, wait briefly, terminate), and when a project is closed or reopened.
5. **MyDAW operations from the chat** follow the external-control rules (one at a time, BUSY while dragging, confirmation for destructive operations, no dialogs).
6. **Files**: `Sources/Chat/` (`ClaudeSession.swift`, `ClaudeStreamParser.swift`, `ChatModel.swift`, `ChatPanelView.swift`, `ChatMessageViews.swift`, `ClaudeLocator.swift`). Finding `claude` moves from `ControlCenter.claudeExecutablePath()` to `ClaudeLocator` and is shared.

## 6. Stages

| Stage | Contents | Verification | Estimate |
|---|---|---|---|
| C1. Conversation | Start the CLI, parse input/output, show text, send / interrupt, overlay, chat button, key capture | Ask in MyDAW; the reply streams in. Space while it replies does not start playback | 2 days |
| C2. Tools and permissions | Tool call display, permission prompts, MyDAW's MCP, guidance when external control is off | "Play from bar 5" works after a permission prompt | 1–2 days |
| C3. Window and conversations | The window form, remembered form and size, new conversation, past conversations, per-project conversations | Operate from the window; reopen MyDAW and continue the previous conversation | 2 days |
| C4. Finish | File drop, better Markdown, tokens and cost, guidance without Claude Code, manual (jp/en) | Guidance in a state like a fresh Mac (no Claude Code) | 1–2 days |

Stage 3 of external control (editing commands) resumes once this chat works; the editing commands can then be tried from the chat as they are built.

### Progress

- 2026-12-19: C1 and most of C2 implemented (to be built once the user quits MyDAW). `Sources/Chat/` (`ClaudeLocator`: where Claude Code is and the login shell's environment; `ClaudeProcess`: starting the CLI and its input/output; `ChatCenter`: the conversation and permission prompts; `ChatPanelView`: panel, button, input). The CLI is started with `--permission-prompt-tool stdio` and gets an `initialize` control_request first (without it no permission prompt arrives and tools are denied; checked on 2026-12-19). Permission prompts are `can_use_tool` (tool_name, display_name, input, description, permission_suggestions); answers are `behavior: allow` (`updatedInput`; "always" passes the suggestions as `updatedPermissions`) or `deny`. While the input has focus, the play button's Space shortcut is removed. The CLI input/output part was tested on its own with one round trip.

## 7. Caveats

- Cost: conversations count against the user's Claude plan (or API key), as in VS Code.
- Public release: without Claude Code, the button shows only installation guidance.
- The CLI's input/output format may change between Claude Code versions. The parser ignores unknown line types and must not break.

- 2026-12-19: build 4.1.20261219.1428 confirmed by the user (conversation, tools, permission prompts). C3 (separate window, conversations) and C4 come after stage 3 of external control (editing commands).
- 2026-12-19: at the user's request, the past-conversations part of C3 and the text size were done first. A conversation is saved after every reply, when a new or another conversation is opened, and at quit, to `~/Library/Application Support/MyDAW/ChatHistory/<ID>.json` (at most 200, oldest removed; only conversations where the user wrote something). The header's clock button lists them (title = first message, date, project folder name). Opening one shows it to read; writing on continues it with `--resume`. A conversation from another project cannot be continued by Claude, so it starts afresh below the old messages (a notice says so). Entries can be deleted from the list. Per-project lists and the separate window are not done yet.
- 2026-12-19: setting "Chat: operate MyDAW without asking" (default off, `MyDAW.chatAutoAllowMyDAW`). When on, the CLI starts with `--allowedTools mcp__mydaw`, so MyDAW tools run without the permission prompt; editing files, running commands and the like still ask. The CLI reads it only at start, so a change restarts the CLI at the next message (the conversation continues with `--resume`).
- 2026-12-19: setting "Chat: run commands and edit files without asking" added (build 1734). When on, `--allowedTools` also gets Bash / Read / Edit / Write / MultiEdit / NotebookEdit / Glob / Grep / LS / WebFetch / WebSearch / TodoWrite. Deny rules in the user's own Claude Code settings still win. Off by default.
- 2026-12-19: three layouts (build 2049). The header menu switches overlay / side panel / floating window, remembered in `MyDAW.chatLayout`. The floating window is `ChatWindowController` (frame saved as `MyDAW.ChatWindow`) and stacks like plug-in windows (shares their identifier, so `setPluginWindowsFloating` handles it). Its input field holding the keyboard does not take Space (play) from the main window.
- 2026-12-21: fixed ⌘C / ⌘V sometimes not working in the chat (build 4.2.20261221.1215). Cause 1: selecting a message's text makes a non-editable, selectable field editor first responder; MainDAWView's key monitor did not count it as text editing and took ⌘C as a clip copy (confirmed with synthetic events in a test app). Cause 2: the input NSTextView was one line tall, so a click below it hit the clip view; the "click outside the text drops focus" handling took the keyboard away and ⌘V pasted clips. Fix: ⌘C / ⌘X / ⌘V / ⌘A are not taken while selectable text has focus or in the chat window; ⌘V moves to the chat input and pastes there; the input's text view fills its box and a click on the margin focuses it.

## 8. Open items (deferred)

- **Guidance for first-time users (2026-12-19, deferred by the user; done in C4)**: when the chat opens, check `claude auth status --json` and guide by state.
  - No Claude Code → how to install it (implemented).
  - Installed but not signed in (`loggedIn: false`) → "Sign in to Claude" with a "Sign In" button (starts `claude auth login` in Terminal; sign-in happens in the browser). Today only a red error appears after sending a message.
  - Signed in → show the plan (`subscriptionType`, e.g. "Claude Pro") in the header.
  - External control off → "Turn on external control" button (implemented).
  - Note: MyDAW never checks the subscription itself; Claude Code's stored login is used and the server handles plan and usage.

- **Other AIs (2026-12-19, deferred by the user)**:
  - External control is MCP, so MCP-capable AI apps (Claude Desktop, Cursor, GitHub Copilot in VS Code, Gemini CLI, Codex CLI, LM Studio, etc.) can already use it. The manual will give registration examples (each app's support checked at that time).
  - The built-in chat is Claude Code only for now. To support others, split the chat so the per-AI connection (backend) can be swapped, keeping the view, conversation display and permission prompts shared. Candidates: A: run another vendor's CLI (Gemini CLI, Codex CLI) as a child process (works on that vendor's subscription; each input/output format needs its own support); B: MyDAW calls an OpenAI-style API directly (one implementation covers OpenAI, Gemini, local Ollama / LM Studio, but needs an API key and billing, and tools such as file operations are MyDAW's own).
  - Considered once the chat is finished with Claude.
  - Unchecked: which wins between the user-config `mydaw` and the `--mcp-config` `mydaw` the chat passes. Check while finishing C2; rename the chat's entry if needed (e.g. `mydaw-chat`).

## 10. Decisions (2026-12-19)

1. **The fixed form is a separate window** (§4.2), switchable with the overlay.
2. **Use the Claude Code CLI.** Priority: usable on the user's current Claude subscription billing, and easy for other users. Requirement: a Claude Code plan and Claude Code installed (the VS Code extension alone is enough). No API-key mode inside MyDAW.
3. **Guidance for those without it**: when Claude Code is missing or not signed in, the chat shows how to install it and sign in (with a button that opens Terminal to start signing in).
