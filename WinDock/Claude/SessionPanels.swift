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

    @Published private(set) var openIDs: [String] = []
    private var panels: [String: NSPanel] = [:]
    private var cancellable: AnyCancellable?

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
        // Shown without taking the keyboard from the app the user is in: the panel is for reading.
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
        guard cancellable == nil else { return }
        cancellable = AgentStatusService.shared.$sessions
            .receive(on: RunLoop.main)
            .sink { [weak self] sessions in
                guard let self else { return }
                for id in self.openIDs where sessions[id] == nil { self.hide(id) }
            }
    }

    private func makePanel(for id: String) -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: Self.size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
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
    private func layout() {
        guard let screen = ChatPanelManager.taskbarScreen else { return }
        let taskbarTop = ChatPanelManager.taskbarTop(on: screen)
        let chipOrder = AgentStatusService.shared.chips.map(\.id)
        let order = chipOrder.filter { openIDs.contains($0) } + openIDs.filter { !chipOrder.contains($0) }
        let gap: CGFloat = 10
        for (index, id) in order.reversed().enumerated() {
            let x = screen.frame.maxX - gap - CGFloat(index + 1) * Self.size.width - CGFloat(index) * gap
            panels[id]?.setFrame(NSRect(x: max(screen.frame.minX + gap, x), y: taskbarTop + 8,
                                        width: Self.size.width, height: Self.size.height), display: true)
        }
    }
}

// MARK: - The panel

struct SessionPanelView: View {
    let sessionID: String
    let onClose: () -> Void
    @ObservedObject private var service = AgentStatusService.shared
    @StateObject private var transcript = SessionTranscriptModel()

    var body: some View {
        VStack(spacing: 0) {
            if let session = service.sessions[sessionID] {
                header(session)
                Divider()
                messages(session)
                Divider()
                footer(session)
            } else {
                Spacer()
                Text("This session has ended.").foregroundStyle(.secondary)
                Button("Close", action: onClose).padding(.top, 6)
                Spacer()
            }
        }
        .frame(width: SessionPanelManager.size.width, height: SessionPanelManager.size.height)
        .onAppear { if let s = service.sessions[sessionID] { transcript.reload(s) } }
        .onChange(of: service.sessions[sessionID]?.updatedAt) { _, _ in
            if let s = service.sessions[sessionID] { transcript.reload(s) }
        }
    }

    private func header(_ session: AgentSession) -> some View {
        HStack(spacing: 8) {
            AgentStatusIcon(state: session.state, size: 9)
            VStack(alignment: .leading, spacing: 1) {
                Text(session.project).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                if !session.subtitle.isEmpty {
                    Text(session.subtitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            panelButton("folder", "Open folder") { service.openFolder(session) }
                .disabled(session.cwd.isEmpty)
            panelButton("xmark", "Close panel", action: onClose)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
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
                    ForEach(transcript.items) { item in
                        TranscriptRow(item: item)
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

    private func footer(_ session: AgentSession) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(agentStateLabel(session.state))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(session.state == .needsYou ? Color.orange : Color.secondary)
                Text("· \(session.hostName) · \(agentElapsed(session.firstActivity, now: service.now))")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if session.state == .needsYou, !session.detail.isEmpty {
                Text(MessageBubble.markdown(session.detail))
                    .font(.system(size: 12))
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
            }
            HStack(spacing: 6) {
                Button(session.state == .needsYou ? "\(ClaudeCLI.openLabel(session)) to answer"
                                                  : ClaudeCLI.openLabel(session)) {
                    ClaudeCLI.open(session)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(red: 0.85, green: 0.47, blue: 0.34))
                Button("Dismiss") {
                    onClose()
                    service.dismiss(session)
                }
                .buttonStyle(.bordered)
                Spacer()
            }
            .controlSize(.small)
        }
        .padding(12)
    }

    private func panelButton(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
        .help(label)
        .accessibilityLabel(label)
    }
}

struct TranscriptRow: View {
    let item: TranscriptItem
    @State private var expanded = false

    var body: some View {
        switch item.kind {
        case .tool:
            HStack(spacing: 5) {
                Image(systemName: "wrench.and.screwdriver").font(.system(size: 9))
                Text(item.text).lineLimit(1).truncationMode(.tail)
            }
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.secondary)
            .padding(.leading, 4)
        case .user:
            HStack {
                Spacer(minLength: 40)
                bubble(Color.accentColor.opacity(0.22), lines: 6)
            }
        case .assistant:
            HStack {
                bubble(Color.primary.opacity(0.07), lines: 14)
                Spacer(minLength: 16)
            }
        }
    }

    /// Long messages are cut to a few lines; click to see all of it.
    private func bubble(_ fill: Color, lines: Int) -> some View {
        Text(MessageBubble.markdown(item.text))
            .font(.system(size: 12))
            .lineLimit(expanded ? nil : lines)
            .textSelection(.enabled)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 10).fill(fill))
            .onTapGesture(count: 2) { expanded.toggle() }
            .help(expanded ? "Double-click to shorten" : "Double-click to show all")
    }
}
