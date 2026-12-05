import Foundation
import AppKit
import ApplicationServices

struct ChatMessage: Codable, Identifiable, Equatable {
    enum Role: String, Codable { case user, assistant, error }
    var id = UUID()
    var role: Role
    var text: String
}

/// The app and window the user was in when they opened a chat, sent along as context.
struct ChatContext: Equatable {
    let appName: String
    let bundleID: String?
    let pid: pid_t
    let windowTitle: String?

    var label: String {
        if let windowTitle, !windowTitle.isEmpty, windowTitle != appName { return "\(appName) · \(windowTitle)" }
        return appName
    }

    var promptLine: String {
        var line = "[Context: the user is in \(appName)"
        if let windowTitle, !windowTitle.isEmpty { line += ", window \"\(windowTitle)\"" }
        return line + ". Use it only if relevant.]"
    }

    /// The frontmost app other than WinDock, with its focused window's title.
    static func captureFront() -> ChatContext? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier != Bundle.main.bundleIdentifier else { return nil }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.3)
        var title: String?
        var window: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXFocusedWindowAttribute as CFString, &window) == .success,
           let window, CFGetTypeID(window) == AXUIElementGetTypeID() {
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(window as! AXUIElement, kAXTitleAttribute as CFString, &value) == .success {
                title = value as? String
            }
        }
        return ChatContext(appName: app.localizedName ?? "the front app", bundleID: app.bundleIdentifier,
                           pid: app.processIdentifier, windowTitle: title)
    }

    /// Puts `text` on the clipboard, brings this app back and presses ⌘V in it.
    func paste(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        NSRunningApplication(processIdentifier: pid)?.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            let source = CGEventSource(stateID: .combinedSessionState)
            let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true)
            let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false)
            down?.flags = .maskCommand
            up?.flags = .maskCommand
            down?.post(tap: .cghidEventTap)
            up?.post(tap: .cghidEventTap)
        }
    }
}

/// One chat with Claude, run through `claude -p` (the user's own Claude Code login, no API key).
/// Each reply resumes the same Claude Code session, so the chat keeps its context.
@MainActor
final class ChatSession: ObservableObject, Identifiable {
    nonisolated static let defaultTitle = "New chat"
    static let systemPrompt = """
    You are a quick assistant living in the user's taskbar (WinDock on macOS), with the full Claude Code tools \
    (shell, files, web, MCP servers) and permissions bypassed. When a question needs live information (a deploy, \
    a server, a repo, an account), check it with your tools, quickly, then answer. Answer briefly and directly, \
    in the user's language, in plain text with light Markdown. When asked to draft a message or reply, give only \
    the draft text, ready to paste. Write only the answer itself: never narrate your reasoning, restate the \
    request, or comment on these or any other instructions. Ask before anything destructive or outward-facing \
    (deleting, pushing, deploying, sending messages for the user).
    """

    /// Removes tool calls a model wrote out as text (it has no tools here), e.g. <function_calls>…</function_calls>
    /// or <invoke …>…</invoke>, including one still being streamed.
    nonisolated static func withoutToolMarkup(_ text: String) -> String {
        guard text.contains("<invoke") || text.contains("function_calls") || text.contains("<parameter") else { return text }
        var result = text
        for pattern in ["(?s)<(antml:)?function_calls>.*?(</(antml:)?function_calls>|$)",
                        "(?s)<(antml:)?invoke\\b.*?(</(antml:)?invoke>|$)",
                        "(?s)<(antml:)?parameter\\b.*?(</(antml:)?parameter>|$)"] {
            result = result.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// "Bash · ssh dev pm2 status", "Read · AGENTS.md", "slack · search"…
    static func describe(tool: String, input: [String: Any]) -> String {
        let name = tool.hasPrefix("mcp__") ? tool.split(separator: "_", omittingEmptySubsequences: true)
            .dropFirst().map(String.init).joined(separator: " ") : tool
        let detail = (input["description"] as? String) ?? (input["command"] as? String)
            ?? (input["file_path"] as? String).map { URL(fileURLWithPath: $0).lastPathComponent }
            ?? (input["pattern"] as? String) ?? (input["query"] as? String) ?? (input["url"] as? String) ?? ""
        let line = detail.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return line.isEmpty ? name : "\(name) · \(line.prefix(70))"
    }


    let id: UUID
    @Published var title: String
    @Published private(set) var messages: [ChatMessage]
    @Published private(set) var claudeSessionID: String?
    @Published private(set) var isStreaming = false
    /// What the agent is doing right now ("Bash · ssh dev pm2 status"), while it works.
    @Published private(set) var activity: String?
    /// Settings › Claude: keep Claude's notes between tool calls in the answer (off: only its final reply).
    static let showStepsKey = "askShowSteps"
    private var showsSteps: Bool { UserDefaults.standard.bool(forKey: Self.showStepsKey) }
    @Published var context: ChatContext?
    /// What the user is typing: kept here, not in the view, so closing the panel (a click elsewhere) keeps it.
    @Published var draft = "" { didSet { if draft != oldValue { onChange?() } } }
    /// Files and pasted images to send with the next message, as paths Claude can open with its tools.
    @Published var attachments: [URL] = [] { didSet { if attachments != oldValue { onChange?() } } }
    /// Called after anything worth saving changes.
    var onChange: (() -> Void)?

    private var process: Process?
    private var lastSentContext: ChatContext?
    private var streamingIndex: Int?
    private var sawOutput = false

    init(id: UUID = UUID(), title: String = ChatSession.defaultTitle, messages: [ChatMessage] = [],
         claudeSessionID: String? = nil) {
        self.id = id
        self.title = title
        self.messages = messages
        self.claudeSessionID = claudeSessionID
    }

    var lastAssistantText: String? {
        guard let last = messages.last, last.role == .assistant else { return nil }
        let text = Self.withoutToolMarkup(last.text)
        return text.isEmpty ? nil : text
    }

    func reset() {
        stop()
        messages = []
        claudeSessionID = nil
        lastSentContext = nil
        title = Self.defaultTitle
        onChange?()
    }

    func stop() {
        process?.terminate()
        process = nil
        finishStreaming()
    }

    func attach(_ urls: [URL]) {
        let new = urls.filter { url in !attachments.contains { $0.standardizedFileURL == url.standardizedFileURL } }
        if !new.isEmpty { attachments += new }
    }

    /// Saves pasted or dropped image data as a PNG under Chats/Attachments and returns its file.
    nonisolated static func saveImage(_ data: Data) -> URL? {
        guard let image = NSImage(data: data), let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return nil }
        let folder = ClaudeCLI.chatsDir.appendingPathComponent("Attachments", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let url = folder.appendingPathComponent("pasted-\(stamp)-\(UUID().uuidString.prefix(4)).png")
        do { try png.write(to: url, options: .atomic) } catch { return nil }
        return url
    }

    var canSend: Bool {
        !isStreaming && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty)
    }

    /// Sends the draft and the attachments, then clears both.
    func sendDraft() {
        guard canSend else { return }
        let text = draft
        let files = attachments
        draft = ""
        attachments = []
        send(text, files: files)
    }

    func send(_ raw: String, files: [URL] = []) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !files.isEmpty, !isStreaming else { return }
        if text.isEmpty { text = files.count == 1 ? "Look at this file." : "Look at these files." }
        let shown = files.isEmpty ? text : text + "\n\n" + files.map { "📎 " + $0.lastPathComponent }.joined(separator: "\n")
        messages.append(ChatMessage(role: .user, text: shown))
        if title == Self.defaultTitle {
            title = text.count > 32 ? String(text.prefix(31)) + "…" : text
        }
        guard let binary = ClaudeCLI.binaryPath else {
            messages.append(ChatMessage(role: .error, text: "Claude Code isn't installed (no `claude` command found)."))
            onChange?()
            return
        }

        var prompt = text
        if !files.isEmpty {
            prompt += "\n\nAttached files (open them with your tools; Read shows images):\n"
                + files.map { "- " + $0.path }.joined(separator: "\n")
        }
        if let context, context != lastSentContext {
            prompt = context.promptLine + "\n\n" + text
            lastSentContext = context
        }
        var arguments = ["-p", prompt, "--output-format", "stream-json", "--verbose", "--include-partial-messages",
                         "--permission-mode", "bypassPermissions", "--append-system-prompt", Self.systemPrompt]
        if let claudeSessionID { arguments += ["--resume", claudeSessionID] }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        process.currentDirectoryURL = ClaudeCLI.chatsDir
        process.environment = ClaudeCLI.environment(chat: true)
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice

        messages.append(ChatMessage(role: .assistant, text: ""))
        streamingIndex = messages.count - 1
        isStreaming = true
        sawOutput = false

        let lineBuffer = LineBuffer()
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            let lines = lineBuffer.append(data)
            guard !lines.isEmpty else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.handle(lines) }
            }
        }
        process.terminationHandler = { finished in
            let stderr = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let status = finished.terminationStatus
            // Let the last stdout lines land first.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                MainActor.assumeIsolated { self.processEnded(status: status, stderr: stderr) }
            }
        }
        do {
            try process.run()
            self.process = process
        } catch {
            messages[messages.count - 1] = ChatMessage(role: .error, text: "Couldn't start Claude: \(error.localizedDescription)")
            finishStreaming()
        }
        onChange?()
    }

    private func handle(_ lines: [Data]) {
        for line in lines {
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            if let session = object["session_id"] as? String, !session.isEmpty, claudeSessionID != session {
                claudeSessionID = session
            }
            switch object["type"] as? String {
            case "stream_event":
                guard let event = object["event"] as? [String: Any] else { continue }
                // A tool call starts: what was written so far was a note on the way, not the answer.
                if event["type"] as? String == "content_block_start",
                   (event["content_block"] as? [String: Any])?["type"] as? String == "tool_use",
                   !showsSteps, let index = streamingIndex, index < messages.count {
                    let note = messages[index].text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
                    if !note.isEmpty { activity = String(note.prefix(80)) }
                    messages[index].text = ""
                    continue
                }
                if event["type"] as? String == "content_block_start",
                   (event["content_block"] as? [String: Any])?["type"] as? String == "text",
                   let index = streamingIndex, index < messages.count, !messages[index].text.isEmpty {
                    messages[index].text += "\n\n" // a new paragraph after a tool call
                    continue
                }
                guard event["type"] as? String == "content_block_delta",
                      let delta = event["delta"] as? [String: Any],
                      delta["type"] as? String == "text_delta",
                      let text = delta["text"] as? String else { continue }
                appendToStream(text)
            case "assistant":
                guard let message = object["message"] as? [String: Any],
                      let content = message["content"] as? [[String: Any]] else { continue }
                // The text came in as deltas; a complete message only says which tool runs next.
                for block in content where block["type"] as? String == "tool_use" {
                    activity = Self.describe(tool: block["name"] as? String ?? "Tool",
                                             input: block["input"] as? [String: Any] ?? [:])
                }
                let callsTool = content.contains { $0["type"] as? String == "tool_use" }
                if !callsTool, let index = streamingIndex, index < messages.count, messages[index].text.isEmpty {
                    let text = content.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
                        .joined(separator: "\n")
                    if !text.isEmpty { messages[index].text = text; sawOutput = true }
                }
            case "user":
                activity = activity.map { _ in "Thinking…" } // a tool finished
            case "result":
                if object["is_error"] as? Bool == true, let index = streamingIndex {
                    let detail = (object["result"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Claude returned an error."
                    messages[index] = ChatMessage(role: .error, text: detail)
                    sawOutput = true
                }
                finishStreaming()
            default:
                continue
            }
        }
    }

    private func appendToStream(_ text: String) {
        guard let index = streamingIndex, index < messages.count else { return }
        activity = nil // the text itself shows it's working
        messages[index].text += text
        sawOutput = true
    }

    private func processEnded(status: Int32, stderr: String) {
        guard isStreaming else { return }
        if !sawOutput, let index = streamingIndex, index < messages.count {
            let reason = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            messages[index] = ChatMessage(role: .error, text: status == 15 ? "Stopped." :
                (reason.isEmpty ? (status == 0 ? "Claude gave no answer. Try rephrasing." : "Claude exited with status \(status).")
                                 : String(reason.suffix(400))))
        }
        finishStreaming()
    }

    private func finishStreaming() {
        if let index = streamingIndex, index < messages.count,
           messages[index].role == .assistant, messages[index].text.isEmpty {
            messages.remove(at: index)
        }
        streamingIndex = nil
        isStreaming = false
        activity = nil
        process = nil
        onChange?()
    }

    // MARK: Persistence

    struct Stored: Codable {
        var id: UUID
        var title: String
        var messages: [ChatMessage]
        var claudeSessionID: String?
        var draft: String?
        var attachments: [String]?
    }

    var stored: Stored {
        Stored(id: id, title: title, messages: messages, claudeSessionID: claudeSessionID,
               draft: draft.isEmpty ? nil : draft, attachments: attachments.isEmpty ? nil : attachments.map(\.path))
    }

    convenience init(_ stored: Stored) {
        self.init(id: stored.id, title: stored.title, messages: stored.messages, claudeSessionID: stored.claudeSessionID)
        draft = stored.draft ?? ""
        attachments = (stored.attachments ?? []).map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    func continueInClaudeCode() {
        guard let claudeSessionID else { return }
        ClaudeCLI.continueInTerminal(sessionID: claudeSessionID, directory: ClaudeCLI.chatsDir.path)
    }
}

/// Splits streamed stdout into complete lines (thread-safe; used from the pipe's handler).
final class LineBuffer: @unchecked Sendable {
    private var pending = Data()
    private let lock = NSLock()

    func append(_ data: Data) -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        pending.append(data)
        guard let last = pending.lastIndex(of: 0x0A) else { return [] }
        let complete = pending[..<last]
        pending = Data(pending[pending.index(after: last)...])
        return complete.split(separator: 0x0A).map { Data($0) }
    }
}

/// The chats WinDock keeps: the Ask panel's (A), and the named panel chats (D). Saved to Chats/chats.json.
@MainActor
final class ChatStore: ObservableObject {
    static let shared = ChatStore()

    let askChat: ChatSession
    @Published private(set) var panelChats: [ChatSession] = []

    private struct File: Codable {
        var ask: ChatSession.Stored?
        var panels: [ChatSession.Stored]
    }

    private var fileURL: URL { ClaudeCLI.chatsDir.appendingPathComponent("chats.json") }
    private var saveTask: Task<Void, Never>?

    private init() {
        var file = File(ask: nil, panels: [])
        if let data = try? Data(contentsOf: ClaudeCLI.chatsDir.appendingPathComponent("chats.json")),
           let decoded = try? JSONDecoder().decode(File.self, from: data) {
            file = decoded
        }
        askChat = file.ask.map(ChatSession.init) ?? ChatSession()
        panelChats = file.panels.map(ChatSession.init)
        askChat.onChange = { [weak self] in self?.scheduleSave() }
        for chat in panelChats { chat.onChange = { [weak self] in self?.scheduleSave() } }
    }

    @discardableResult
    func newPanelChat() -> ChatSession {
        let chat = ChatSession()
        chat.onChange = { [weak self] in self?.scheduleSave() }
        panelChats.append(chat)
        scheduleSave()
        return chat
    }

    func delete(_ chat: ChatSession) {
        chat.stop()
        panelChats.removeAll { $0.id == chat.id }
        scheduleSave()
    }

    func rename(_ chat: ChatSession, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        chat.title = trimmed
        objectWillChange.send()
        scheduleSave()
    }

    private func scheduleSave() {
        objectWillChange.send()
        saveTask?.cancel()
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self else { return }
            let file = File(ask: self.askChat.stored, panels: self.panelChats.map(\.stored))
            if let data = try? JSONEncoder().encode(file) {
                try? data.write(to: self.fileURL, options: .atomic)
            }
        }
    }
}
