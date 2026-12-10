import Foundation
import AppKit
import Combine

enum AgentKind: String { case claude, codex }

enum AgentState: Int, Comparable {
    /// idle: a Claude app session with nothing going on (no hook event since WinDock started).
    case needsYou, working, done, idle
    static func < (a: AgentState, b: AgentState) -> Bool { a.rawValue < b.rawValue }
}

/// One Claude Code or Codex session, as seen through the hook events.
struct AgentSession: Identifiable, Equatable {
    let id: String
    let agent: AgentKind
    let sessionID: String
    var cwd: String = ""
    var hostBundleID: String?
    var hostSessionID: String?
    var pid: Int32?
    /// Started through the Claude ↔ Codex bridge: the other agent asked for it.
    var bridged = false
    /// One of Relay's WhatsApp chats.
    var relayChat = false
    var state: AgentState = .done
    var detail: String = ""
    /// The session's name (Claude Code's title for it), if it has one yet.
    var title: String = ""
    /// What the user last asked it.
    var lastPrompt: String = ""
    /// The Claude app's one-line summary of where the session stands (the sidebar's second line).
    var summary: String = ""
    /// The Claude app's answer buttons for its last message ("Yes, push it", "Not yet").
    var answerActions: [String] = []
    /// The permission prompt the session is stopped at, if any.
    var permission: PermissionAsk?
    var transcriptPath: String = ""
    /// Set for a Claude desktop app session: it stays on the taskbar until it's archived in the app.
    var desktopLocalID: String?
    /// The Claude app chat that started this session as a side session (its local id).
    var parentLocalID: String?
    var environment: SessionEnvironment?
    /// The process ended (SessionEnd, or it's gone): a terminal or Codex session then fades like a finished task.
    var ended = false
    var endedAt: Date?
    /// False until the user has prompted it: an idle session that was only opened is not shown.
    var hasActivity = false
    var firstActivity: Date
    var updatedAt: Date
    var stateSince: Date

    /// A Claude app session that isn't in an environment (the app lists it under Recents).
    var isRecent: Bool { desktopLocalID != nil && environment == nil }

    var project: String {
        if let driver { return driver == .relay || cwd.isEmpty ? driver.name : "\(driver.name) · \(URL(fileURLWithPath: cwd).lastPathComponent)" }
        if let environment, !environment.name.isEmpty { return environment.name }
        return cwd.isEmpty ? String(sessionID.prefix(8)) : URL(fileURLWithPath: cwd).lastPathComponent
    }

    /// Second line of a chip: the session's title, else what it was last asked.
    var subtitle: String {
        let text = title.isEmpty ? lastPrompt : title
        return text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    }

    var hostName: String {
        if let driver { return driver.name }
        switch hostBundleID {
        case "com.anthropic.claudefordesktop": return "Claude app"
        case "com.openai.codex": return "Codex app"
        case "com.mitchellh.ghostty": return "Ghostty"
        case "com.apple.Terminal": return "Terminal"
        case Bundle.main.bundleIdentifier: return "WinDock task"
        default: return agent == .codex ? "Codex" : "Claude Code"
        }
    }
}

/// One line of agents/events.jsonl, as written by the windock-agent-hook script.
struct AgentEvent: Decodable {
    var agent: String?
    var host: String?
    var hostSession: String?
    var pid: String?
    /// "1" when the session runs inside the Claude ↔ Codex bridge.
    var bridge: String?
    var ts: Double?
    var session: String?
    var cwd: String?
    var event: String?
    var ntype: String?
    var message: String?
    var tool: String?
    /// For a permission prompt: what the tool call is for (its reason, description, command, URL or file).
    var about: String?
    /// For a computer-use access prompt: the apps it asks for.
    var apps: String?
    var question: String?
    var last: String?
    var asks: Bool?
    var prompt: String?
    var transcript: String?
    /// Not written by the hook: filled in from the transcript by the reader.
    var title: String?
}

/// Follows agents/events.jsonl on a background queue and hands new events to the main actor.
final class AgentEventReader: @unchecked Sendable {
    private let url: URL
    private let queue = DispatchQueue(label: "windock.agent-events")
    private var source: DispatchSourceFileSystemObject?
    private var offset: UInt64 = 0
    private var remainder = Data()
    private var titleCache: [String: String] = [:]
    private let onEvents: ([AgentEvent]) -> Void

    init(url: URL, onEvents: @escaping ([AgentEvent]) -> Void) {
        self.url = url
        self.onEvents = onEvents
    }

    func start() {
        queue.async {
            if !FileManager.default.fileExists(atPath: self.url.path) {
                FileManager.default.createFile(atPath: self.url.path, contents: nil)
            }
            self.readNew()
            self.watch()
        }
    }

    private func watch() {
        source?.cancel()
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                                                           eventMask: [.write, .extend, .delete, .rename],
                                                           queue: queue)
        src.setEventHandler { [weak self, weak src] in
            guard let self, let src else { return }
            if src.data.contains(.delete) || src.data.contains(.rename) {
                // The file was replaced: start over on the new one.
                self.offset = 0
                self.remainder = Data()
                self.queue.asyncAfter(deadline: .now() + 0.5) {
                    if !FileManager.default.fileExists(atPath: self.url.path) {
                        FileManager.default.createFile(atPath: self.url.path, contents: nil)
                    }
                    self.readNew()
                    self.watch()
                }
                return
            }
            self.readNew()
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        source = src
    }

    private func readNew() {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        if size < offset {
            offset = 0
            remainder = Data()
        }
        try? handle.seek(toOffset: offset)
        let data = handle.readDataToEndOfFile()
        offset += UInt64(data.count)
        let buffer = remainder + data
        guard let lastNewline = buffer.lastIndex(of: 0x0A) else {
            remainder = buffer
            return
        }
        remainder = Data(buffer[buffer.index(after: lastNewline)...])
        let decoder = JSONDecoder()
        var events: [AgentEvent] = buffer[..<lastNewline].split(separator: 0x0A).compactMap {
            try? decoder.decode(AgentEvent.self, from: Data($0))
        }
        for index in events.indices where events[index].event == "Stop" && (events[index].last ?? "").isEmpty {
            if let text = Self.lastAssistantText(transcriptPath: events[index].transcript ?? "") {
                events[index].last = String(text.prefix(300))
                events[index].asks = text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?")
            }
        }
        // Session titles live in the transcripts; read them once per session per batch, off the main thread.
        var lastIndex: [String: Int] = [:]
        for (index, event) in events.enumerated() where !(event.transcript ?? "").isEmpty {
            lastIndex[event.session ?? ""] = index
        }
        for index in lastIndex.values {
            let path = events[index].transcript ?? ""
            let kind = events[index].event ?? ""
            if let cached = titleCache[path], kind != "Stop", kind != "UserPromptSubmit" {
                events[index].title = cached
            } else if let title = Self.sessionTitle(transcriptPath: path) {
                titleCache[path] = title
                events[index].title = title
            }
        }
        // Keep the log small: everything up to here is applied, so start it over.
        if offset > 2_000_000 && remainder.isEmpty {
            truncate(url.path, 0)
            offset = 0
        }
        if !events.isEmpty { onEvents(events) }
    }

    /// The title Claude Code keeps for a session (the name shown in the Claude app), from the transcript's tail.
    static func sessionTitle(transcriptPath: String) -> String? {
        guard !transcriptPath.isEmpty, let handle = FileHandle(forReadingAtPath: transcriptPath) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 524_288 ? size - 524_288 : 0)
        let data = handle.readDataToEndOfFile()
        let keys: [(marker: String, field: String)] = [
            ("\"type\":\"custom-title\"", "customTitle"), ("\"type\":\"agent-name\"", "agentName"),
            ("\"type\":\"summary\"", "summary"),
        ]
        for line in data.split(separator: 0x0A).reversed() {
            guard line.count < 4096, let text = String(data: Data(line), encoding: .utf8),
                  let key = keys.first(where: { text.contains($0.marker) }),
                  let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let title = object[key.field] as? String, !title.isEmpty else { continue }
            return title
        }
        return nil
    }

    /// The last assistant text in a Claude Code transcript (only its tail is read).
    static func lastAssistantText(transcriptPath: String) -> String? {
        guard !transcriptPath.isEmpty, let handle = FileHandle(forReadingAtPath: transcriptPath) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 262_144 ? size - 262_144 : 0)
        let data = handle.readDataToEndOfFile()
        for line in data.split(separator: 0x0A).reversed() {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  object["type"] as? String == "assistant",
                  let message = object["message"] as? [String: Any],
                  let content = message["content"] as? [[String: Any]] else { continue }
            let text = content.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
                .joined(separator: "\n")
            if !text.isEmpty { return text }
        }
        return nil
    }
}

/// What every Claude Code / Codex session is doing, built from the hook events.
@MainActor
final class AgentStatusService: ObservableObject {
    static let shared = AgentStatusService()

    /// Finished sessions stay on the taskbar this long.
    static let doneChipLifetime: TimeInterval = 600
    /// A "working" session that has said nothing for this long is treated as gone.
    static let staleWorking: TimeInterval = 3 * 3600

    @Published private(set) var sessions: [String: AgentSession] = [:]
    @Published private(set) var now = Date()
    @Published var mutedUntil: Date? {
        didSet { UserDefaults.standard.set(mutedUntil?.timeIntervalSince1970, forKey: "agentInboxMutedUntil") }
    }

    /// Dismissed chips stay hidden across restarts (the event log is replayed on launch) until the
    /// session does something new.
    private var dismissedAt: [String: Date] = [:] {
        didSet {
            UserDefaults.standard.set(dismissedAt.mapValues { $0.timeIntervalSince1970 }, forKey: Self.dismissedKey)
        }
    }
    private static let dismissedKey = "agentChipsDismissedAt"
    /// Sessions whose panel is open stay on the taskbar even after a finished chip would fade.
    @Published var pinnedIDs: Set<String> = []
    private var reader: AgentEventReader?
    private var desktopWatcher: DesktopSessionWatcher?
    /// Claude app sessions by local id and by Claude Code session id, to route hook events to their chip.
    private var desktopKeyByLocal: [String: String] = [:]
    private var desktopKeyByCLI: [String: String] = [:]
    /// Claude Code session ids of scheduled tasks' runs: those show under the Scheduled button, not as chips.
    @Published var scheduledRunCLIs: Set<String> = []
    /// Claude Code ids of archived Claude app sessions: archived means gone from the taskbar too.
    @Published var archivedCLIs: Set<String> = []
    private var tickTask: Task<Void, Never>?

    private init() {
        let muted = UserDefaults.standard.double(forKey: "agentInboxMutedUntil")
        mutedUntil = muted > Date().timeIntervalSince1970 ? Date(timeIntervalSince1970: muted) : nil
        // Events older than a day are ignored anyway, so older dismissals can go.
        let saved = UserDefaults.standard.dictionary(forKey: Self.dismissedKey) as? [String: Double] ?? [:]
        let cutoff = Date().addingTimeInterval(-24 * 3600)
        dismissedAt = saved.mapValues { Date(timeIntervalSince1970: $0) }.filter { $0.value > cutoff }
    }

    func start() {
        guard reader == nil else { return }
        AgentHookInstaller.refreshScriptIfInstalled()
        let url = ClaudeCLI.agentsDir.appendingPathComponent("events.jsonl")
        reader = AgentEventReader(url: url) { events in
            Task { @MainActor in AgentStatusService.shared.apply(events) }
        }
        reader?.start()
        desktopWatcher = DesktopSessionWatcher { records, scheduled, archived in
            Task { @MainActor in
                AgentStatusService.shared.applyDesktop(records)
                AgentStatusService.shared.scheduledRunCLIs = Set(scheduled.flatMap { $0.runs.map(\.cliSessionID) })
                AgentStatusService.shared.archivedCLIs = archived
                ScheduledTasksStore.shared.tasks = scheduled
            }
        }
        desktopWatcher?.start()
        AppLogger.shared.info("AgentStatusService watching \(url.path) and the Claude app's sessions")
    }

    // MARK: Views

    private func isVisible(_ s: AgentSession) -> Bool {
        guard s.hasActivity || s.desktopLocalID != nil else { return false }
        if let dismissed = dismissedAt[s.id], s.updatedAt <= dismissed { return false }
        return true
    }

    /// Taskbar chips, in a stable order: every Claude app session until it's archived (like the app's sidebar),
    /// and terminal / Codex / WinDock-task sessions while their process runs, plus a while after it ends.
    var chips: [AgentSession] {
        sessions.values.filter { s in
            guard isVisible(s), !s.isReadOnly, !scheduledRunCLIs.contains(s.sessionID),
                  !archivedCLIs.contains(s.sessionID) else { return false }
            if s.desktopLocalID != nil || pinnedIDs.contains(s.id) { return true }
            guard s.ended else { return true }
            return now.timeIntervalSince(s.endedAt ?? s.stateSince) < Self.doneChipLifetime
        }
        .sorted { a, b in
            let ra = a.environment?.order ?? Int.max, rb = b.environment?.order ?? Int.max
            return ra != rb ? ra < rb : a.firstActivity < b.firstActivity
        }
    }

    /// Sessions something else drives (see SessionDriver), from the last day: working ones first, then the newest.
    var backgroundSessions: [AgentSession] {
        sessions.values.filter { s in
            s.isReadOnly && isVisible(s) && !scheduledRunCLIs.contains(s.sessionID) && !archivedCLIs.contains(s.sessionID)
        }
        .sorted { a, b in a.state != b.state ? a.state < b.state : a.stateSince > b.stateSince }
    }

    func list(_ state: AgentState) -> [AgentSession] {
        sessions.values.filter { s in
            guard isVisible(s), !s.isReadOnly, s.state == state else { return false }
            return state != .done || Calendar.current.isDateInToday(s.stateSince)
        }
        .sorted { $0.stateSince > $1.stateSince }
    }

    var needsYouCount: Int { list(.needsYou).count }

    /// What the hooks last said about a scheduled task's run (nil when they never saw it).
    func scheduledRunState(cli: String) -> AgentState? {
        guard !cli.isEmpty, let s = sessions["claude:\(cli)"], !s.ended else { return nil }
        return s.state
    }
    var isMuted: Bool { (mutedUntil ?? .distantPast) > now }

    // MARK: Actions

    func open(_ session: AgentSession) {
        ClaudeCLI.open(session)
    }

    func dismiss(_ session: AgentSession) {
        dismissedAt[session.id] = Date()
        objectWillChange.send()
    }

    func openFolder(_ session: AgentSession) {
        guard !session.cwd.isEmpty else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: session.cwd))
    }

    func mute(for interval: TimeInterval) {
        mutedUntil = interval > 0 ? Date().addingTimeInterval(interval) : nil
        scheduleTick()
    }

    /// A headless task WinDock just started (E): shown at once, before its first hook event arrives.
    func addPendingTask(sessionID: String, cwd: String, prompt: String) {
        let id = "claude:\(sessionID)"
        let date = Date()
        var s = AgentSession(id: id, agent: .claude, sessionID: sessionID,
                             firstActivity: date, updatedAt: date, stateSince: date)
        s.cwd = cwd
        s.hostBundleID = Bundle.main.bundleIdentifier
        s.state = .working
        s.detail = prompt
        s.lastPrompt = prompt
        s.hasActivity = true
        if let previous = sessions[id] {
            s.firstActivity = previous.firstActivity // a reply keeps the chip where it was
            s.title = previous.title
        }
        sessions[id] = s
        scheduleTick()
    }

    /// A headless task whose process ended without a Stop event (it failed to start, or was killed).
    func markTaskEnded(sessionID: String, detail: String) {
        let id = "claude:\(sessionID)"
        guard var s = sessions[id] else { return }
        if s.state == .working {
            s.state = .done
            s.detail = detail
            s.stateSince = Date()
        }
        s.ended = true
        s.endedAt = Date()
        s.updatedAt = Date()
        sessions[id] = s
        scheduleTick()
    }

    // MARK: Events

    private func apply(_ events: [AgentEvent]) {
        let cutoff = Date().addingTimeInterval(-24 * 3600)
        for event in events {
            guard let sessionID = event.session, !sessionID.isEmpty else { continue }
            let date = event.ts.map { Date(timeIntervalSince1970: $0) } ?? Date()
            guard date > cutoff else { continue }
            let agent = AgentKind(rawValue: event.agent ?? "") ?? .claude
            var id = "\(agent.rawValue):\(sessionID)"
            if let host = event.hostSession, let key = desktopKeyByLocal[host] {
                id = key
            } else if agent == .claude, let key = desktopKeyByCLI[sessionID] {
                id = key
            }
            let kind = event.event ?? ""

            if kind == "SessionEnd", var desktop = sessions[id], desktop.desktopLocalID != nil {
                // The Claude app stopped the session's process; the session itself lives on in the app.
                if desktop.state == .working { desktop.state = .idle; desktop.stateSince = date }
                sessions[id] = desktop
                continue
            }
            if kind == "SessionEnd" {
                // Keep what a finished session said (a one-shot `claude -p` ends right after answering);
                // nobody can answer an ended session, so it counts as done. Idle ones just go.
                if var ended = sessions[id], ended.hasActivity {
                    if ended.state != .done { ended.stateSince = date }
                    ended.state = .done
                    ended.updatedAt = max(ended.updatedAt, date)
                    ended.pid = nil
                    ended.ended = true
                    ended.endedAt = date
                    sessions[id] = ended
                } else {
                    sessions[id] = nil
                }
                continue
            }
            var s = sessions[id] ?? AgentSession(id: id, agent: agent, sessionID: sessionID,
                                                 firstActivity: date, updatedAt: date, stateSince: date)
            if s.desktopLocalID == nil {
                // A Claude app session keeps the app's folder and title; the hook's cwd follows every `cd`.
                if AgentSession.isRelayFolder(event.cwd ?? "") { s.relayChat = true }
                // Relay's chat stays Relay's (its folder names it) even if someone resumes it elsewhere.
                if let cwd = event.cwd, !cwd.isEmpty, !s.relayChat || AgentSession.isRelayFolder(cwd) { s.cwd = cwd }
                if let host = event.host, !host.isEmpty {
                    s.hostBundleID = host
                } else if let pid = event.pid, !pid.isEmpty, Int32(pid) != s.pid,
                          s.hostBundleID != Bundle.main.bundleIdentifier {
                    s.hostBundleID = nil // a new process took the session over, outside any app
                }
                if let hostSession = event.hostSession, !hostSession.isEmpty { s.hostSessionID = hostSession }
            }
            if kind != "Stop", s.ended { s.ended = false; s.endedAt = nil }
            if let pid = event.pid.flatMap({ Int32($0) }) { s.pid = pid }
            if event.bridge == "1" { s.bridged = true }
            if let path = event.transcript, !path.isEmpty,
               !s.relayChat || s.transcriptPath.isEmpty || AgentSession.isRelayFolder(event.cwd ?? "") {
                s.transcriptPath = path
            }
            if s.desktopLocalID == nil, let title = event.title, !title.isEmpty { s.title = title }
            s.updatedAt = max(s.updatedAt, date)

            if kind != "PermissionRequest", kind != "Notification" { s.permission = nil }
            func set(_ wanted: AgentState, _ detail: String?) {
                // A question in a session something else drives goes to its driver (Relay asks in WhatsApp).
                let state = wanted == .needsYou && s.isReadOnly ? (kind == "Stop" ? .done : .working) : wanted
                if !s.hasActivity {
                    s.hasActivity = true
                    s.firstActivity = date
                }
                if s.state != state { s.stateSince = date }
                s.state = state
                if let detail, !detail.isEmpty { s.detail = detail }
            }

            switch kind {
            case "UserPromptSubmit":
                // The app also submits its own wrapped messages (<task-notification>, <cross-session-message>…).
                let prompt = (event.prompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let typed = prompt.hasPrefix("<") ? "" : prompt
                if !typed.isEmpty { s.lastPrompt = typed }
                set(.working, typed)
            case "PreToolUse":
                let question = event.question ?? ""
                set(.needsYou, event.tool == "ExitPlanMode" ? "Plan ready for your review" : question)
            case "PermissionRequest":
                let ask = PermissionAsk(tool: event.tool ?? "", about: event.about ?? "", apps: event.apps ?? "")
                s.permission = ask
                set(.needsYou, ask.title)
            case "Notification":
                let type = event.ntype ?? ""
                if type == "permission_prompt" || type == "elicitation_dialog" {
                    set(.needsYou, event.message)
                }
            case "PostToolUse":
                // A tool just ran: the agent is working again (after an approval, or a session that was
                // already running before WinDock started watching).
                if s.state != .working || !s.hasActivity { set(.working, nil) }
            case "Stop":
                let last = event.last ?? ""
                let asks = event.asks == true || (last.count < 300 && Self.endsWithQuestion(last))
                set(asks ? .needsYou : .done, last.isEmpty ? "Finished" : last)
            default:
                break // SessionStart: metadata only, the session shows once it does something.
            }
            sessions[id] = s
        }
        prune()
        scheduleTick()
        nameRelayChats()
    }

    private func nameRelayChats() {
        for s in sessions.values where s.driver == .relay && s.title.isEmpty {
            let (id, sessionID, cwd) = (s.id, s.sessionID, s.cwd)
            Task { @MainActor in
                guard let name = await RelayChatNames.shared.name(sessionID: sessionID, cwd: cwd) else { return }
                if sessions[id]?.title.isEmpty == true { sessions[id]?.title = name }
            }
        }
    }

    /// Mirrors the Claude app's sidebar: one chip per session that isn't archived. Hook events (applied by id
    /// "desktop:<local id>") give it its state; an archived or deleted session's chip goes away.
    func applyDesktop(_ records: [DesktopSessionRecord]) {
        var byLocal: [String: String] = [:]
        var byCLI: [String: String] = [:]
        for record in records {
            let key = "desktop:\(record.localID)"
            byLocal[record.localID] = key
            byCLI[record.cliSessionID] = key
            // Events that came in before this record was read were filed under the Claude Code session id.
            let earlier = sessions.removeValue(forKey: "claude:\(record.cliSessionID)")
            var s = sessions[key] ?? earlier ?? AgentSession(id: key, agent: .claude, sessionID: record.cliSessionID,
                                                             firstActivity: record.createdAt,
                                                             updatedAt: record.lastActivityAt,
                                                             stateSince: record.lastActivityAt)
            if sessions[key] == nil && earlier == nil { s.state = .idle }
            s = AgentSession(id: key, agent: .claude, sessionID: record.cliSessionID, cwd: record.cwd,
                             hostBundleID: SessionReply.claudeBundleID, hostSessionID: record.localID, pid: s.pid,
                             state: s.state, detail: s.detail, title: record.title, lastPrompt: s.lastPrompt,
                             summary: record.summary, answerActions: record.answerActions,
                             transcriptPath: record.transcriptPath.isEmpty ? s.transcriptPath : record.transcriptPath,
                             desktopLocalID: record.localID, parentLocalID: record.parentLocalID,
                             environment: record.environment.flatMap { $0.name.isEmpty ? nil : $0 },
                             ended: false, endedAt: nil,
                             hasActivity: true, firstActivity: record.createdAt,
                             updatedAt: max(s.updatedAt, record.lastActivityAt), stateSince: s.stateSince)
            if sessions[key] != s { sessions[key] = s }
        }
        for (id, s) in sessions where s.desktopLocalID != nil && byLocal[s.desktopLocalID!] == nil {
            sessions[id] = nil // archived (or deleted) in the Claude app
        }
        desktopKeyByLocal = byLocal
        desktopKeyByCLI = byCLI
    }

    /// "Which one?", "**Which one?**", "¿Cuál prefieres?" — ignoring Markdown and quotes after the mark.
    nonisolated static func endsWithQuestion(_ text: String) -> Bool {
        let trailing = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "*_`)]\"'»"))
        return text.trimmingCharacters(in: trailing).hasSuffix("?")
    }

    private func prune() {
        let date = Date()
        for (id, s) in sessions {
            let age = date.timeIntervalSince(s.updatedAt)
            let deadProcess = s.pid.map { kill($0, 0) == -1 && errno == ESRCH } ?? false
            if s.desktopLocalID != nil {
                // Claude app sessions go only when archived (applyDesktop); a silent "working" one is idle.
                if s.state == .working && (age > Self.staleWorking || (deadProcess && age > 60)) {
                    var idle = s
                    idle.state = .idle
                    idle.stateSince = date
                    sessions[id] = idle
                }
                continue
            }
            if deadProcess && age > 60 && !s.ended {
                var gone = s
                gone.ended = true
                gone.endedAt = date
                if gone.state == .working { gone.state = .done; gone.stateSince = date }
                sessions[id] = gone
            } else if s.state == .working && age > Self.staleWorking {
                sessions[id] = nil
            } else if age > 24 * 3600 {
                sessions[id] = nil
            }
        }
    }

    /// Refreshes `now` when the next finished chip should fade or the mute ends, instead of polling.
    private func scheduleTick() {
        now = Date()
        tickTask?.cancel()
        var next: Date?
        for s in sessions.values where s.ended && s.desktopLocalID == nil && isVisible(s) {
            let expiry = (s.endedAt ?? s.stateSince).addingTimeInterval(Self.doneChipLifetime)
            if expiry > now { next = min(next ?? expiry, expiry) }
        }
        if let mutedUntil, mutedUntil > now { next = min(next ?? mutedUntil, mutedUntil) }
        guard let next else { return }
        tickTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(max(1, next.timeIntervalSinceNow + 0.5)))
            guard !Task.isCancelled, let self else { return }
            self.prune()
            self.scheduleTick()
        }
    }
}

/// A permission prompt a session stopped at, as its hook described it.
struct PermissionAsk: Equatable {
    let tool: String
    let about: String
    let apps: String

    var isComputerAccess: Bool { tool.hasSuffix("request_access") }

    /// What the app's prompt says, as close as WinDock can tell.
    var title: String {
        if isComputerAccess { return "Claude wants to use \(apps.isEmpty ? "apps" : apps) on your computer" }
        switch tool {
        case "Bash": return "Claude wants to run a command"
        case "Edit", "Write", "MultiEdit", "NotebookEdit": return "Claude wants to change a file"
        case "WebFetch": return "Claude wants to open a web page"
        case "": return "Claude wants to use a tool"
        default:
            let name = tool.hasPrefix("mcp__") ? tool.split(separator: "__").dropFirst().joined(separator: " · ") : tool
            return "Claude wants to use \(name.replacingOccurrences(of: "_", with: " "))"
        }
    }

    /// The label of the app's allow button.
    var allowLabel: String { isComputerAccess ? "Allow for this session" : "Allow" }
}
