import SwiftUI
import AppKit
import SQLite3

/// Sessions another program drives (Relay answering WhatsApp, Codex asking Claude, a script's `claude -p`).
/// Nothing on screen holds them, and resuming one would put a second Claude on it, so WinDock only shows them:
/// they get no chip, just a row under one button, and a panel without a reply box.
enum SessionDriver: Equatable {
    case relay, codex, claude, script

    var name: String {
        switch self {
        case .relay: return "Relay"
        case .codex: return "Codex"
        case .claude: return "Claude"
        case .script: return "Script"
        }
    }

    var symbol: String {
        switch self {
        case .relay: return "message"
        case .codex: return "chevron.left.forwardslash.chevron.right"
        case .claude: return "sparkle"
        case .script: return "terminal"
        }
    }
}

extension AgentSession {
    static let relayFolder = "/Library/Application Support/WhatsAppCodexBridge/"
    static func isRelayFolder(_ path: String) -> Bool { path.contains(relayFolder) }

    /// Who drives the session, when that isn't the user. Nil for the Claude and Codex apps' own sessions,
    /// terminals and WinDock's tasks.
    var driver: SessionDriver? {
        if desktopLocalID != nil || hostSessionID?.hasPrefix("local_") == true { return nil }
        if relayChat { return .relay }
        switch agent {
        case .claude:
            if bridged || hostBundleID == "com.openai.codex" { return .codex }
            return hostBundleID == nil ? .script : nil
        case .codex:
            return bridged ? .claude : nil
        }
    }

    var isReadOnly: Bool { driver != nil }
}

/// Names Relay's sessions after their WhatsApp chat. Relay's database is only ever read.
actor RelayChatNames {
    static let shared = RelayChatNames()
    private var names: [String: String] = [:]

    func name(sessionID: String, cwd: String) -> String? {
        if let known = names[sessionID] { return known }
        // …/WhatsAppCodexBridge/data[/accounts/<id>]/workspaces/<chat>
        guard cwd.contains(AgentSession.relayFolder), let end = cwd.range(of: "/workspaces/") else { return nil }
        let path = cwd[..<end.lowerBound] + "/bridge.sqlite"
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(String(path), &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(db, 500)
        let sql = """
            SELECT coalesce(nullif(k.name, ''), nullif(c.name, ''), nullif(k.notify, ''))
            FROM claude_sessions s LEFT JOIN contacts k ON k.jid = s.chat_jid LEFT JOIN chats c ON c.jid = s.chat_jid
            WHERE s.session_id = ?
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        sqlite3_bind_text(statement, 1, sessionID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
        let name = String(cString: text)
        names[sessionID] = name
        return name
    }
}

/// One button for every session of the last day that something else drives; a spinner while one works.
struct BackgroundSessionsButton: View {
    @ObservedObject private var service = AgentStatusService.shared
    @AppStorage("dockSize") private var dockSize: DockSize = .medium
    @State private var showList = false

    var body: some View {
        let sessions = service.backgroundSessions
        if !sessions.isEmpty {
            let working = sessions.filter { $0.state == .working }.count
            let help = "Background sessions (\(sessions.count))" + (working > 0 ? " · \(working) working" : "")
            Button { showList.toggle() } label: {
                ClaudeIconView(name: "Chats", fallback: "bubble.left.and.bubble.right", size: 15)
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: dockSize.isCompact ? 24 : 28)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(showList ? 0.14 : 0.06)))
                    .overlay(alignment: .bottomTrailing) {
                        if working > 0 {
                            SpinnerBadge().background(Circle().fill(Color(nsColor: .windowBackgroundColor)).padding(-1.5))
                                .offset(x: 2, y: 2)
                        }
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(help)
            .accessibilityLabel(help)
            .popover(isPresented: $showList, arrowEdge: .top) {
                BackgroundSessionsList(onOpen: { showList = false })
            }
        }
    }
}

struct BackgroundSessionsList: View {
    var onOpen: () -> Void
    @ObservedObject private var service = AgentStatusService.shared
    @State private var contentHeight: CGFloat = 60

    var body: some View {
        ScrollView {
            VStack(spacing: 2) {
                ForEach(service.backgroundSessions) { session in
                    BackgroundSessionRow(session: session, now: service.now) {
                        onOpen()
                        SessionPanelManager.shared.show(session)
                    }
                }
            }
            .padding(8)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .frame(width: 340, height: min(contentHeight, 420))
        .focusEffectDisabled()
    }
}

private struct BackgroundSessionRow: View {
    let session: AgentSession
    let now: Date
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 9) {
                SessionChipIcon(session: session, size: 24)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(session.subtitle.isEmpty ? session.project : session.subtitle)
                            .font(.system(size: 12, weight: .semibold)).lineLimit(1)
                        Spacer(minLength: 4)
                        Text(agentElapsed(session.stateSince, now: now))
                            .font(.system(size: 10.5)).foregroundStyle(.secondary).fixedSize()
                    }
                    Text(line).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding(.horizontal, 7).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(hovering ? 0.08 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Show the conversation")
        .contextMenu {
            Button("Open folder") { AgentStatusService.shared.openFolder(session) }.disabled(session.cwd.isEmpty)
            Button("Hide") { AgentStatusService.shared.dismiss(session) }
        }
    }

    private var line: String {
        let detail = session.detail.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let plain = detail.replacingOccurrences(of: "**", with: "")
        return plain.isEmpty ? session.project : "\(session.project) · \(plain)"
    }
}
