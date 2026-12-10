import SwiftUI
import AppKit
import Combine

// MARK: - Reading a session's transcript

/// One readable step of an agent session: what the user said, what the agent answered, or a tool it used.
struct TranscriptItem: Identifiable, Equatable {
    enum Kind { case user, assistant, tool }
    let id: Int
    let kind: Kind
    let text: String
}

enum TranscriptReader {
    /// How much of the end of a transcript is read. Claude Code transcripts grow to tens of MB.
    static let tailBytes: UInt64 = 1_048_576
    static let maxItems = 80

    /// The latest steps of a Claude Code (projects/*.jsonl) or Codex (sessions/rollout-*.jsonl) transcript.
    static func load(path: String, agent: AgentKind) -> [TranscriptItem] {
        guard !path.isEmpty, let handle = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > tailBytes ? size - tailBytes : 0
        try? handle.seek(toOffset: start)
        var lines = handle.readDataToEndOfFile().split(separator: 0x0A)
        if start > 0, !lines.isEmpty { lines.removeFirst() } // the first line is cut in half

        var items: [TranscriptItem] = []
        func add(_ kind: TranscriptItem.Kind, _ text: String) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            items.append(TranscriptItem(id: items.count, kind: kind, text: trimmed))
        }
        for line in lines {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            if agent == .codex {
                codexItems(object, add: add)
            } else {
                claudeItems(object, add: add)
            }
        }
        return Array(items.suffix(maxItems))
    }

    private static func claudeItems(_ object: [String: Any], add: (TranscriptItem.Kind, String) -> Void) {
        let type = object["type"] as? String
        guard type == "user" || type == "assistant",
              object["isSidechain"] as? Bool != true, object["isMeta"] as? Bool != true,
              let message = object["message"] as? [String: Any] else { return }
        if let text = message["content"] as? String {
            if type == "user", !isWrapper(text) { add(.user, text) }
            return
        }
        guard let content = message["content"] as? [[String: Any]] else { return }
        for block in content {
            switch block["type"] as? String {
            case "text":
                let text = block["text"] as? String ?? ""
                if type == "assistant" {
                    add(.assistant, text)
                } else if !isWrapper(text) {
                    add(.user, text)
                }
            case "tool_use":
                let name = block["name"] as? String ?? "Tool"
                if hiddenTools.contains(where: { name.hasSuffix($0) }) { continue }
                add(.tool, toolLine(name: block["name"] as? String ?? "Tool", input: block["input"] as? [String: Any]))
            default:
                break // thinking, tool results, images
            }
        }
    }

    private static func codexItems(_ object: [String: Any], add: (TranscriptItem.Kind, String) -> Void) {
        guard object["type"] as? String == "response_item", let payload = object["payload"] as? [String: Any] else { return }
        switch payload["type"] as? String {
        case "message":
            let role = payload["role"] as? String
            guard role == "user" || role == "assistant",
                  let content = payload["content"] as? [[String: Any]] else { return }
            let text = content.compactMap { $0["text"] as? String }.joined(separator: "\n")
            if role == "assistant" {
                add(.assistant, text)
            } else if !isWrapper(text) && !text.hasPrefix("# AGENTS.md") {
                add(.user, text)
            }
        case "function_call", "custom_tool_call", "local_shell_call":
            add(.tool, payload["name"] as? String ?? "Tool")
        default:
            break
        }
    }

    /// Bookkeeping tools that say nothing about the work (task lists, tool loading, chapter marks).
    private static let hiddenTools = ["update_plan", "ToolSearch", "mark_chapter", "TodoWrite", "TaskUpdate",
                                      "TaskCreate"]

    /// Text the app adds around a prompt (system reminders, command wrappers, environment blocks).
    private static func isWrapper(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<")
    }

    /// "Bash · git status", "Edit · DockView.swift": the tool and what it was pointed at.
    static func toolLine(name: String, input: [String: Any]?) -> String {
        guard let input else { return name }
        let detail: String? = {
            for key in ["description", "command", "file_path", "path", "pattern", "url", "query", "prompt"] {
                if let value = input[key] as? String, !value.isEmpty {
                    return key == "file_path" || key == "path" ? URL(fileURLWithPath: value).lastPathComponent : value
                }
            }
            return nil
        }()
        // mcp__server__tool_name → tool_name
        let short = name.hasPrefix("mcp__") ? (name.components(separatedBy: "__").last ?? name) : name
        guard let detail else { return short }
        let oneLine = detail.split(whereSeparator: \.isNewline).first.map(String.init) ?? detail
        return "\(short) · \(oneLine.prefix(90))"
    }
}

/// The transcript shown in one session panel, reloaded (off the main thread) whenever the session changes.
@MainActor
final class SessionTranscriptModel: ObservableObject {
    @Published private(set) var items: [TranscriptItem] = []
    @Published private(set) var loaded = false
    private var loadTask: Task<Void, Never>?

    func reload(_ session: AgentSession) {
        loadTask?.cancel()
        let path = session.transcriptPath
        let agent = session.agent
        let delay = loaded ? 400 : 0 // hook events come in bursts while a tool runs
        loadTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
            guard !Task.isCancelled else { return }
            let items = await Task.detached(priority: .utility) {
                TranscriptReader.load(path: path, agent: agent)
            }.value
            guard !Task.isCancelled, let self else { return }
            self.items = items
            self.loaded = true
        }
    }
}

// MARK: - Panels above the taskbar

/// Agent sessions opened from their chips, as panels side by side above the taskbar (like docked chats).
@MainActor
final class SessionPanelManager: ObservableObject {
    static let shared = SessionPanelManager()
    static let size = NSSize(width: 380, height: 500)
    static let askPanelWidth: CGFloat = 400

    @Published private(set) var openIDs: [String] = []
    private var panels: [String: KeyablePanel] = [:]
    private var cancellables: Set<AnyCancellable> = []

    func isOpen(_ id: String) -> Bool { openIDs.contains(id) }

    func toggle(_ session: AgentSession) {
        isOpen(session.id) ? hide(session.id) : show(session)
    }

    func show(_ session: AgentSession) {
        let panel = panels[session.id] ?? makePanel(for: session.id)
        panels[session.id] = panel
        if !openIDs.contains(session.id) { openIDs.append(session.id) }
        AgentStatusService.shared.pinnedIDs.insert(session.id)
        watchSessions()
        layout()
        // Shown without taking the keyboard from the app the user is in; clicking the reply box makes it key.
        panel.orderFrontRegardless()
    }

    func hide(_ id: String) {
        panels.removeValue(forKey: id)?.close()
        openIDs.removeAll { $0 == id }
        AgentStatusService.shared.pinnedIDs.remove(id)
        layout()
    }

    func hideAll() {
        for id in openIDs { hide(id) }
    }

    /// Closes the panel of a session that went away (dismissed, or ended and pruned), and keeps the order in step.
    private func watchSessions() {
        guard cancellables.isEmpty else { return }
        AgentStatusService.shared.$sessions
            .receive(on: RunLoop.main)
            .sink { [weak self] sessions in
                guard let self else { return }
                for id in self.openIDs where sessions[id] == nil { self.hide(id) }
            }
            .store(in: &cancellables)
        // The Ask panel opens at the right edge: move the session panels left of it while it's open.
        ClaudeUI.shared.$askPresented
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] open in self?.layout(askOpen: open, animate: true) }
            .store(in: &cancellables)
    }

    private func makePanel(for id: String) -> KeyablePanel {
        let panel = KeyablePanel(contentRect: NSRect(origin: .zero, size: Self.size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let view = SessionPanelView(sessionID: id, onClose: { [weak self] in self?.hide(id) })
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        panel.contentView = NSHostingView(rootView: view)
        return panel
    }

    /// Open panels sit side by side from the right edge, in the chips' order, just above the taskbar.
    private func layout(askOpen: Bool? = nil, animate: Bool = false) {
        guard let screen = ChatPanelManager.taskbarScreen else { return }
        let askOpen = askOpen ?? ClaudeUI.shared.askPresented
        let taskbarTop = ChatPanelManager.taskbarTop(on: screen)
        let chipOrder = AgentStatusService.shared.chips.map(\.id)
        let order = chipOrder.filter { openIDs.contains($0) } + openIDs.filter { !chipOrder.contains($0) }
        let gap: CGFloat = 10
        // The Ask popover is 380 wide and hangs from the Ask button at the right end of the taskbar.
        let right = screen.frame.maxX - (askOpen ? Self.askPanelWidth + gap : 0)
        for (index, id) in order.reversed().enumerated() {
            let x = right - gap - CGFloat(index + 1) * Self.size.width - CGFloat(index) * gap
            let frame = NSRect(x: max(screen.frame.minX + gap, x), y: taskbarTop + 8,
                               width: Self.size.width, height: Self.size.height)
            panels[id]?.setFrame(frame, display: true, animate: animate)
        }
    }
}

// MARK: - Replying to a session

/// Sends a reply typed in a session panel to where the session runs. Neither the Claude app nor Claude Code
/// takes messages from outside, so for the Claude app WinDock opens the session and types the reply into it.
@MainActor
enum SessionReply {
    enum Route: Equatable {
        /// The Claude desktop app: open the session by its link, paste, press Return.
        case claudeApp
        /// A headless task WinDock started: `claude -p --resume` in its folder (nothing else holds it).
        case headless
        /// Something else drives it (Relay, Codex, a script): WinDock only shows it.
        case readOnly
        /// A terminal or the Codex app: WinDock can't tell which tab or thread is the session's.
        case elsewhere
    }

    static let claudeBundleID = "com.anthropic.claudefordesktop"

    static func route(_ session: AgentSession) -> Route {
        if session.isReadOnly { return .readOnly }
        if session.hostSessionID?.hasPrefix("local_") == true { return .claudeApp }
        if session.agent == .claude,
           session.hostBundleID == nil || session.hostBundleID == Bundle.main.bundleIdentifier { return .headless }
        return .elsewhere
    }

    /// The reply with the attached files' paths added, for where files can't be pasted as attachments.
    static func withPaths(_ text: String, _ files: [URL]) -> String {
        guard !files.isEmpty else { return text }
        let list = "Attached files:\n" + files.map { "- " + $0.path }.joined(separator: "\n")
        return text.isEmpty ? list : text + "\n\n" + list
    }

    /// What to show in the panel after sending.
    static func send(_ text: String, to session: AgentSession, option: Bool = false, files: [URL] = []) async -> String {
        switch route(session) {
        case .headless:
            AgentTaskRunner.run(prompt: withPaths(text, files), in: URL(fileURLWithPath: session.cwd),
                                resume: session.sessionID)
            return "Sent"
        case .readOnly:
            return "Read-only"
        case .elsewhere:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(withPaths(text, files), forType: .string)
            ClaudeCLI.open(session)
            return "Copied: paste it in \(session.hostName)"
        case .claudeApp:
            return await sendInClaude(text, to: session, option: option, files: files)
        }
    }

    /// Presses Allow or Deny on the permission prompt the session shows in the Claude app.
    static func answerPermission(allow: Bool, in session: AgentSession) async -> String {
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: claudeBundleID).first?.processIdentifier
        else { return "Claude isn't running" }
        ClaudeCLI.open(session)
        let title = session.title
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(150))
            if await Task.detached(operation: { ClaudeAppUI.showing(title: title, pid: pid) }).value {
                // The prompt can draw a moment after the session does.
                for _ in 0..<10 {
                    if await Task.detached(operation: { ClaudeAppUI.pressPermission(allow: allow, pid: pid) }).value {
                        return allow ? "Allowed in Claude" : "Denied in Claude"
                    }
                    try? await Task.sleep(for: .milliseconds(200))
                }
                return "Couldn't find the prompt: answer it in Claude"
            }
        }
        return "Claude didn't show the session: answer it there"
    }

    /// Answers in the Claude app through its accessibility tree, the way a person would: open the session, wait
    /// until its pane really shows that session (its heading is the session's title), then press the answer
    /// button with these words, or put the text in the Prompt box and send it. Nothing is typed into Claude
    /// before the right session is on screen; if it never shows up, the text goes to the clipboard instead.
    /// Images are pasted into Claude's prompt as images (they become attachments there); other files go in as
    /// their paths at the end of the text.
    private static func sendInClaude(_ text: String, to session: AgentSession, option: Bool,
                                     files: [URL] = []) async -> String {
        let images = files.filter(ChatAttachments.isImage)
        let text = withPaths(text, files.filter { !ChatAttachments.isImage($0) })
        func onClipboard(_ note: String) -> String {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(withPaths(text, images), forType: .string)
            return note
        }
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: claudeBundleID).first?.processIdentifier
        else { ClaudeCLI.open(session); return onClipboard("Claude isn't running; your reply is on the clipboard") }
        ClaudeCLI.open(session)
        let title = session.title
        var shown = false
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(150))
            if await Task.detached(operation: { ClaudeAppUI.showing(title: title, pid: pid) }).value { shown = true; break }
        }
        guard shown else { return onClipboard("Claude didn't show the session; your reply is on the clipboard") }

        // An answer button: press it, exactly like clicking it in the app.
        if option, await Task.detached(operation: { ClaudeAppUI.press(button: text, pid: pid) }).value {
            return "Answered in Claude"
        }
        // Text: focus the Prompt box, paste, send.
        guard await Task.detached(operation: { ClaudeAppUI.focusPrompt(pid: pid) }).value else {
            return onClipboard("Couldn't reach Claude's prompt; your reply is on the clipboard")
        }
        for _ in 0..<20 where NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            return onClipboard("Claude isn't in front; your reply is on the clipboard")
        }
        let saved = NSPasteboard.general.string(forType: .string)
        for image in images {
            guard let data = try? Data(contentsOf: image), let picture = NSImage(data: data) else { continue }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([picture])
            postKey(9, command: true)      // ⌘V: Claude attaches the image
            try? await Task.sleep(for: .milliseconds(600))
        }
        if !text.isEmpty {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            postKey(9, command: true)      // ⌘V
            try? await Task.sleep(for: .milliseconds(300))
        }
        postKey(36, command: false)        // Return
        try? await Task.sleep(for: .milliseconds(500))
        NSPasteboard.general.clearContents()
        if let saved { NSPasteboard.general.setString(saved, forType: .string) }
        let left = await Task.detached(operation: { ClaudeAppUI.promptText(pid: pid) }).value
        if let left, !left.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "It's in Claude's prompt: press Return there to send"
        }
        return "Sent in Claude"
    }

    private static func postKey(_ code: CGKeyCode, command: Bool) {
        let source = CGEventSource(stateID: .combinedSessionState)
        let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)
        if command {
            down?.flags = .maskCommand
            up?.flags = .maskCommand
        }
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }
}

// MARK: - The panel

struct SessionPanelView: View {
    let sessionID: String
    let onClose: () -> Void
    @ObservedObject private var service = AgentStatusService.shared
    @ObservedObject private var backgroundTasks = BackgroundTaskTracker.shared
    @StateObject private var transcript = SessionTranscriptModel()
    @ObservedObject private var drafts = ReplyDrafts.shared
    @State private var window = WindowHolder()
    @State private var sending = false
    @State private var sendNote: String?

    var body: some View {
        VStack(spacing: 0) {
            if let session = service.sessions[sessionID] {
                header(session)
                status(session)
                Divider()
                messages(session)
                if !session.isReadOnly {
                    Divider()
                    reply(session)
                }
            } else {
                Spacer()
                Text("This session has ended.").foregroundStyle(.secondary)
                Button("Close", action: onClose).padding(.top, 6)
                    .help("Close this panel")
                Spacer()
            }
        }
        .frame(width: SessionPanelManager.size.width, height: SessionPanelManager.size.height)
        .background(WindowReader(holder: window))
        .attachmentDropAndPaste(window: window) {
            if service.sessions[sessionID]?.isReadOnly == false { drafts.attach($0, to: sessionID) }
        }
        .onAppear { if let s = service.sessions[sessionID] { transcript.reload(s) } }
        .onChange(of: service.sessions[sessionID]?.updatedAt) { _, _ in
            if let s = service.sessions[sessionID] { transcript.reload(s) }
        }
        .onExitCommand(perform: onClose)
    }

    private func header(_ session: AgentSession) -> some View {
        HStack(spacing: 8) {
            SessionChipIcon(session: session, size: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(session.subtitle.isEmpty ? session.project : session.subtitle)
                    .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Text(session.isRecent ? "Recent · \(session.project)" : session.project)
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            // One quiet group of icon buttons, so the title keeps the room.
            HStack(spacing: 0) {
                if !session.isReadOnly {
                    panelButton("arrow.up.forward.app", ClaudeCLI.openLabel(session)) { ClaudeCLI.open(session) }
                }
                panelButton("folder", "Open folder") { service.openFolder(session) }
                    .disabled(session.cwd.isEmpty)
                panelButton("eye.slash", "Hide from the taskbar until it does something new (doesn't archive or stop it)") {
                    onClose()
                    service.dismiss(session)
                }
                Rectangle().fill(Color.primary.opacity(0.12)).frame(width: 1, height: 14).padding(.horizontal, 2)
                panelButton("xmark", "Close panel", action: onClose)
            }
            .padding(2)
            .background(Capsule().fill(Color.primary.opacity(0.06)))
        }
        .padding(.horizontal, 12)
        .padding(.top, 9)
        .padding(.bottom, 4)
    }

    private func status(_ session: AgentSession) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            let tasks = backgroundTasks.tasks(for: session)
            if !tasks.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(tasks) { task in
                        HStack(spacing: 6) {
                            Image(systemName: "gearshape.fill").font(.system(size: 9)).foregroundStyle(.secondary)
                            Text(task.title).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 4)
                            Text(agentElapsed(task.startedAt, now: service.now)).foregroundStyle(.secondary)
                        }
                        .font(.system(size: 11))
                        .help("\(task.kind) running in the background since \(task.startedAt.formatted(date: .omitted, time: .shortened))")
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.05)))
            }
            if session.state == .needsYou, let ask = session.permission {
                permissionCard(ask, session)
            } else if session.state == .needsYou, !session.detail.isEmpty, waitingItemID(session) == nil {
                Text(MessageBubble.markdown(session.detail))
                    .font(.system(size: 12))
                    .lineLimit(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The app's permission prompt, with its buttons: a click presses the same button in the Claude app.
    private func permissionCard(_ ask: PermissionAsk, _ session: AgentSession) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(ask.title).font(.system(size: 12.5, weight: .semibold))
                if !ask.about.isEmpty {
                    Text(ask.about)
                        .font(.system(size: 11.5, design: ask.tool == "Bash" ? .monospaced : .default))
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                        .textSelection(.enabled)
                }
            }
            if SessionReply.route(session) == .claudeApp {
                HStack(spacing: 6) {
                    if sending {
                        ProgressView().controlSize(.small)
                    } else {
                        promptButton("Deny", primary: false, help: "Deny in the Claude app") {
                            answerPermission(session, allow: false)
                        }
                        Spacer(minLength: 0)
                        promptButton(ask.allowLabel, primary: true, help: "\(ask.allowLabel) in the Claude app") {
                            answerPermission(session, allow: true)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.primary.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.orange.opacity(0.45)))
    }

    private func promptButton(_ label: String, primary: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                .padding(.horizontal, 11).padding(.vertical, 5)
                .foregroundStyle(primary ? Color.black : Color.primary)
                .background(RoundedRectangle(cornerRadius: 7)
                    .fill(primary ? Color.white.opacity(0.92) : Color.primary.opacity(0.1)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func answerPermission(_ session: AgentSession, allow: Bool) {
        guard !sending else { return }
        sending = true
        Task {
            let note = await SessionReply.answerPermission(allow: allow, in: session)
            sending = false
            sendNote = note
            try? await Task.sleep(for: .seconds(4))
            if sendNote == note { sendNote = nil }
        }
    }

    private func messages(_ session: AgentSession) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if transcript.items.isEmpty {
                        Text(transcript.loaded
                             ? (session.transcriptPath.isEmpty
                                ? "No transcript for this session yet. It shows once the session does something."
                                : "Nothing to show yet.")
                             : "Loading…")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    let waitingID = waitingItemID(session)
                    ForEach(transcript.items) { item in
                        TranscriptRow(item: item, waiting: item.id == waitingID)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: transcript.items) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
        }
    }

    /// When the session waits on its last answer (a question at the end), that answer is highlighted in place
    /// rather than repeated above. Prompts for a tool, a permission or a plan keep their own box.
    private func waitingItemID(_ session: AgentSession) -> Int? {
        guard session.state == .needsYou,
              let last = transcript.items.last(where: { $0.kind == .assistant }) else { return nil }
        let detail = session.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !detail.isEmpty else { return last.id }
        return last.text.hasPrefix(String(detail.prefix(120))) ? last.id : nil
    }

    private func reply(_ session: AgentSession) -> some View {
        let route = SessionReply.route(session)
        return VStack(alignment: .leading, spacing: 6) {
            // The Claude app's answer buttons for its last message: a click sends that answer.
            if !session.answerActions.isEmpty, session.state != .working, !sending {
                HStack(spacing: 6) {
                    ForEach(Array(session.answerActions.prefix(4).enumerated()), id: \.offset) { index, label in
                        promptButton(label, primary: index == 0, help: "Answer \"\(label)\"") { send(session, text: label) }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
            AttachmentStrip(urls: drafts.files(sessionID)) { drafts.remove($0, from: sessionID) }
            HStack(alignment: .center, spacing: 8) {
                TextField("", text: draftText, prompt: Text(placeholder(route, session)), axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .lineLimit(1...5)
                    .onSubmit { send(session) }
                    .disabled(sending)
                if sending {
                    ProgressView().controlSize(.small).frame(width: 20, height: 20)
                } else {
                    Button { send(session) } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 20))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(canSend ? Color(red: 0.85, green: 0.47, blue: 0.34) : Color.secondary)
                    .disabled(!canSend)
                    .help(routeHelp(route, session))
                }
            }
            }
            .padding(.leading, 12)
            .padding(.trailing, 7)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.07)))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.08)))
            if let sendNote {
                Text(sendNote)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 6)
                    .transition(.opacity)
            }
        }
        .padding(10)
    }

    private func routeHelp(_ route: SessionReply.Route, _ session: AgentSession) -> String {
        switch route {
        case .claudeApp: return "Opens this session in Claude and sends your reply there"
        case .headless: return "Resumes this task with your reply"
        case .readOnly: return ""
        case .elsewhere: return "Copies your reply and opens \(session.hostName); paste it there"
        }
    }

    private func placeholder(_ route: SessionReply.Route, _ session: AgentSession) -> String {
        switch route {
        case .claudeApp, .headless, .readOnly: return session.state == .needsYou ? "Answer…" : "Reply…"
        case .elsewhere: return "Reply (copied for \(session.hostName))…"
        }
    }

    /// The reply box's text lives in ReplyDrafts, so it survives the panel closing.
    private var draftText: Binding<String> {
        Binding(get: { drafts.text(sessionID) }, set: { drafts.setText($0, for: sessionID) })
    }

    private var canSend: Bool {
        !drafts.text(sessionID).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !drafts.files(sessionID).isEmpty
    }

    private func send(_ session: AgentSession, text answer: String? = nil) {
        let text = (answer ?? drafts.text(sessionID)).trimmingCharacters(in: .whitespacesAndNewlines)
        let files = answer == nil ? drafts.files(sessionID) : []
        guard !text.isEmpty || !files.isEmpty, !sending else { return }
        sending = true
        sendNote = nil
        Task { @MainActor in
            let note = await SessionReply.send(text, to: session, option: answer != nil, files: files)
            if answer == nil { drafts.clear(sessionID) }
            sending = false
            withAnimation { sendNote = note }
            try? await Task.sleep(for: .seconds(4))
            if sendNote == note { withAnimation { sendNote = nil } }
        }
    }

    private func panelButton(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .frame(width: 26, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help(label)
        .accessibilityLabel(label)
    }
}

struct TranscriptRow: View {
    let item: TranscriptItem
    /// The message the session is waiting on you about.
    var waiting = false
    @State private var expanded = false

    /// Long messages are cut to this height; "Show more" opens them.
    private static let collapsedHeight: CGFloat = 240

    var body: some View {
        switch item.kind {
        case .tool:
            HStack(spacing: 5) {
                Image(systemName: "wrench.and.screwdriver").font(.system(size: 9))
                Text(item.text).lineLimit(1).truncationMode(.tail)
            }
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundStyle(.tertiary)
            .padding(.leading, 4)
        case .user:
            HStack {
                Spacer(minLength: 40)
                bubble(fill: Color.accentColor.opacity(0.22))
            }
        case .assistant:
            VStack(alignment: .leading, spacing: 4) {
                if waiting {
                    Label("Waiting for you", systemImage: "circle.fill")
                        .labelStyle(WaitingLabelStyle())
                }
                bubble(fill: waiting ? Color.orange.opacity(0.10) : Color.primary.opacity(0.06))
                    .overlay(RoundedRectangle(cornerRadius: 10)
                        .stroke(waiting ? Color.orange.opacity(0.7) : Color.clear, lineWidth: 1))
            }
        }
    }

    private var isLong: Bool { item.text.count > 600 || item.text.filter { $0 == "\n" }.count > 14 }

    private func bubble(fill: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            MarkdownView(text: item.text)
                .frame(maxHeight: isLong && !expanded ? Self.collapsedHeight : nil, alignment: .top)
                .clipped()
                .overlay(alignment: .bottom) {
                    if isLong && !expanded {
                        LinearGradient(colors: [fill.opacity(0), fill], startPoint: .top, endPoint: .bottom)
                            .frame(height: 28)
                            .allowsHitTesting(false)
                    }
                }
            if isLong {
                Button(expanded ? "Show less" : "Show more") { expanded.toggle() }
                    .help(expanded ? "Collapse this message" : "Show the whole message")
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.accentColor)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10).fill(fill))
    }
}

private struct WaitingLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.font(.system(size: 6)).foregroundStyle(Color.orange)
            configuration.title.font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Color.orange)
        }
        .padding(.leading, 4)
    }
}

/// The bits of the Claude app's accessibility tree WinDock needs to answer in a session. Read off the main thread.
enum ClaudeAppUI {
    private static func value(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var result: AnyObject?
        AXUIElementCopyAttributeValue(element, name as CFString, &result)
        return result
    }

    private static func label(_ element: AXUIElement) -> String {
        (value(element, kAXTitleAttribute) as? String) ?? (value(element, kAXDescriptionAttribute) as? String) ?? ""
    }

    /// The first element under root (depth first) that matches.
    private static func find(_ root: AXUIElement, limit: Int = 6000, _ match: (AXUIElement, String, String) -> Bool) -> AXUIElement? {
        var stack = [root], seen = 0
        while let element = stack.popLast(), seen < limit {
            seen += 1
            let role = value(element, kAXRoleAttribute) as? String ?? ""
            if match(element, role, label(element)) { return element }
            if let children = value(element, kAXChildrenAttribute) as? [AXUIElement] { stack.append(contentsOf: children.reversed()) }
        }
        return nil
    }

    /// The session pane (Claude's "Primary pane").
    private static func pane(_ pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let focused = value(app, kAXFocusedWindowAttribute).map { $0 as! AXUIElement }
        guard let window = focused ?? (value(app, kAXWindowsAttribute) as? [AXUIElement])?.first else { return nil }
        return find(window) { _, role, label in role == "AXGroup" && label == "Primary pane" }
    }

    /// Whether the pane shows this session: its first heading is the session's title.
    static func showing(title: String, pid: pid_t) -> Bool {
        guard let pane = pane(pid) else { return false }
        let wanted = title.trimmingCharacters(in: .whitespaces)
        guard let heading = find(pane, limit: 400, { _, role, _ in role == "AXHeading" }) else { return false }
        let shown = label(heading).trimmingCharacters(in: .whitespaces)
        return wanted.isEmpty ? shown != "New session" : shown == wanted
    }

    /// Presses the button whose words are exactly these (an answer option under Claude's last message).
    static func press(button text: String, pid: pid_t) -> Bool {
        guard let pane = pane(pid),
              let button = find(pane, { _, role, label in role == "AXButton" && label == text }) else { return false }
        return AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
    }

    /// Presses the permission prompt's Allow (for this session / once) or Deny button.
    static func pressPermission(allow: Bool, pid: pid_t) -> Bool {
        guard let pane = pane(pid) else { return false }
        let wanted = allow ? ["Allow for this session", "Allow once", "Allow"] : ["Deny"]
        var buttons: [(AXUIElement, String)] = []
        _ = find(pane) { element, role, label in
            if role == "AXButton", label.hasPrefix(allow ? "Allow" : "Deny") { buttons.append((element, label)) }
            return false
        }
        let pick = wanted.lazy.compactMap { name in buttons.first { $0.1 == name || $0.1.hasPrefix(name + " ") } }.first
            ?? buttons.first
        guard let button = pick?.0 else { return false }
        return AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
    }

    private static func prompt(_ pid: pid_t) -> AXUIElement? {
        guard let pane = pane(pid) else { return nil }
        return find(pane) { _, role, label in role == "AXTextArea" && label == "Prompt" }
    }

    static func focusPrompt(pid: pid_t) -> Bool {
        guard let prompt = prompt(pid) else { return false }
        return AXUIElementSetAttributeValue(prompt, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
    }

    static func promptText(pid: pid_t) -> String? {
        prompt(pid).flatMap { value($0, kAXValueAttribute) as? String }
    }
}
