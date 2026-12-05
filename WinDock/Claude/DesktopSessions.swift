import Foundation

/// A Claude app environment (Settings › environments): the sidebar groups sessions under these, each with its
/// own icon and colour.
struct SessionEnvironment: Equatable {
    let id: String
    let name: String
    let icon: String?    // Claude's icon name, e.g. "Beaker"
    let color: String?   // Claude's colour name, e.g. "red"
    let order: Int

    /// The SF Symbol closest to Claude's icon (Claude uses Lucide names); a folder when there's no match.
    var symbol: String {
        let names: [String: String] = [
            "beaker": "flask", "flaskconical": "flask", "flask": "flask", "orbit": "circle.circle",
            "atom": "atom", "globe": "globe", "planet": "circle.circle", "rocket": "paperplane", "code": "chevron.left.forwardslash.chevron.right",
            "terminal": "terminal", "briefcase": "briefcase", "book": "book", "bookopen": "book", "bug": "ladybug",
            "cloud": "cloud", "database": "cylinder", "heart": "heart", "home": "house", "house": "house",
            "leaf": "leaf", "lightbulb": "lightbulb", "music": "music.note", "package": "shippingbox",
            "box": "shippingbox", "palette": "paintpalette", "server": "server.rack", "star": "star", "zap": "bolt",
            "bolt": "bolt", "flame": "flame", "folder": "folder", "wrench": "wrench", "hammer": "hammer",
            "sparkles": "sparkles", "cpu": "cpu", "camera": "camera", "gamepad": "gamecontroller",
            "gamepad2": "gamecontroller", "trophy": "trophy", "shield": "shield", "car": "car", "coffee": "cup.and.saucer",
            "graduationcap": "graduationcap", "school": "graduationcap", "shoppingcart": "cart", "cart": "cart",
            "dollarsign": "dollarsign", "wallet": "wallet.bifold", "chart": "chart.bar", "barchart": "chart.bar",
            "users": "person.2", "user": "person", "mail": "envelope", "phone": "phone", "smartphone": "iphone",
            "monitor": "display", "laptop": "laptopcomputer", "pencil": "pencil", "pen": "pencil", "brush": "paintbrush",
            "map": "map", "compass": "safari", "flag": "flag", "bell": "bell", "lock": "lock", "key": "key",
            "puzzle": "puzzlepiece", "target": "target", "feather": "leaf", "mountain": "mountain.2", "sun": "sun.max",
            "moon": "moon", "cat": "cat", "dog": "dog", "fish": "fish", "bird": "bird", "tree": "tree",
            "gift": "gift", "film": "film", "image": "photo", "layers": "square.stack.3d.up", "settings": "gearshape",
            "cog": "gearshape", "store": "storefront", "building": "building.2", "factory": "building.2",
        ]
        let key = (icon ?? "").lowercased().replacingOccurrences(of: "-", with: "").replacingOccurrences(of: "_", with: "")
        return names[key] ?? "folder"
    }

    /// Claude's preset environments, by id, for every account on this Mac.
    static func load() -> [String: SessionEnvironment] {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/ccd-session-presets.json")
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accounts = root["byAccount"] as? [String: Any] else { return [:] }
        var result: [String: SessionEnvironment] = [:]
        for account in accounts.values {
            guard let presets = (account as? [String: Any])?["presets"] as? [[String: Any]] else { continue }
            let sorted = presets.sorted { ($0["createdAt"] as? Double ?? 0) < ($1["createdAt"] as? Double ?? 0) }
            for (index, preset) in sorted.enumerated() {
                guard let id = preset["id"] as? String else { continue }
                result[id] = SessionEnvironment(id: id, name: preset["name"] as? String ?? "Environment",
                                                icon: preset["icon"] as? String, color: preset["color"] as? String,
                                                order: index)
            }
        }
        return result
    }
}

/// A Claude desktop app session, as the app keeps it on disk (one JSON file per session). The taskbar mirrors
/// the app's sidebar: every session that isn't archived gets a chip.
struct DesktopSessionRecord: Equatable {
    let localID: String          // local_…, used by claude://code/continue?session=
    let cliSessionID: String     // Claude Code's session id (the hooks' session_id, the transcript's name)
    let cwd: String
    let title: String
    /// postTurnSummary.status_detail: what the app's sidebar shows under the title.
    let summary: String
    /// The answer buttons the app shows under Claude's last message (answerBox.actions labels).
    let answerActions: [String]
    let createdAt: Date
    let lastActivityAt: Date
    let transcriptPath: String
    /// nil: not in an environment (the sidebar lists it under Recents).
    let environment: SessionEnvironment?
}

/// Watches ~/Library/Application Support/Claude/claude-code-sessions. Only files that changed are read again,
/// and archived ones are recognised without parsing them (the app writes compact JSON).
final class DesktopSessionWatcher: @unchecked Sendable {
    static let root = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Claude/claude-code-sessions", isDirectory: true)

    private let queue = DispatchQueue(label: "windock.desktop-sessions")
    private var sources: [DispatchSourceFileSystemObject] = []
    private var known: [String: (modified: Date, record: DesktopSessionRecord?, run: ScheduledRunRecord?,
                                 archivedCLI: String?)] = [:]
    private var pending: DispatchWorkItem?
    private var watched: Set<String> = []
    /// Sidebar sessions, scheduled tasks with their runs, and the Claude Code ids of archived app sessions
    /// (their hook events must not bring them back as terminal chips).
    private let onChange: ([DesktopSessionRecord], [ScheduledTaskRecord], Set<String>) -> Void

    init(onChange: @escaping ([DesktopSessionRecord], [ScheduledTaskRecord], Set<String>) -> Void) {
        self.onChange = onChange
    }

    func start() {
        queue.async {
            self.scan()   // also starts watching the folders
        }
    }

    /// The app saves a session by writing a new file and renaming it over the old one, which shows up as a
    /// change to the folder. Bursts are folded into one scan.
    private func watchFolders() {
        sources.forEach { $0.cancel() }
        sources = []
        for folder in sessionFolders() {
            let fd = open(folder.path, O_EVTONLY)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete],
                                                                   queue: queue)
            source.setEventHandler { [weak self] in self?.scheduleScan() }
            source.setCancelHandler { close(fd) }
            source.resume()
            sources.append(source)
        }
    }

    private func scheduleScan() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.scan() }
        pending = work
        queue.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    /// The account signed in to the Claude app. Sessions of other accounts on this Mac can't be opened from it
    /// (a deep link to one starts a new session), so they get no chips.
    static func signedInAccount() -> String? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/config.json")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object["lastKnownAccountUuid"] as? String
    }

    /// Session files sit two levels down: <account>/<organization>/local_<id>.json. Only the signed-in account's.
    private func sessionFolders() -> [URL] {
        let fm = FileManager.default
        var accounts = (try? fm.contentsOfDirectory(at: Self.root, includingPropertiesForKeys: nil)) ?? []
        if let current = Self.signedInAccount(), accounts.contains(where: { $0.lastPathComponent == current }) {
            accounts = accounts.filter { $0.lastPathComponent == current }
        }
        return accounts.flatMap { account in
            ((try? fm.contentsOfDirectory(at: account, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        }
    }

    private func scan() {
        let fm = FileManager.default
        var seen = Set<String>()
        var tasks: [ScheduledTaskRecord] = []
        for folder in sessionFolders() {
            tasks += ScheduledTaskRecord.load(folder.appendingPathComponent("scheduled-tasks.json"))
            let files = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for file in files where file.lastPathComponent.hasPrefix("local_") && file.pathExtension == "json" {
                seen.insert(file.path)
                let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                    ?? .distantPast
                if let cached = known[file.path], cached.modified == modified { continue }
                let read = Self.read(file)
                known[file.path] = (modified, read.record, read.run, read.archivedCLI)
            }
        }
        for path in known.keys where !seen.contains(path) { known[path] = nil }
        let folders = Set(sessionFolders().map(\.path))
        if folders != watched { watched = folders; watchFolders() }
        let environments = SessionEnvironment.load()
        let runs = Dictionary(grouping: known.values.compactMap(\.run), by: \.taskID)
        for index in tasks.indices {
            tasks[index].runs = (runs[tasks[index].id] ?? []).sorted { $0.createdAt > $1.createdAt }
        }
        let records = known.values.compactMap(\.record).map { record in
            guard let env = record.environment, let current = environments[env.id] else { return record }
            return DesktopSessionRecord(localID: record.localID, cliSessionID: record.cliSessionID, cwd: record.cwd,
                                        title: record.title, summary: record.summary,
                                        answerActions: record.answerActions, createdAt: record.createdAt,
                                        lastActivityAt: record.lastActivityAt, transcriptPath: record.transcriptPath,
                                        environment: current)
        }
        onChange(records, tasks.sorted { $0.sortDate > $1.sortDate }, Set(known.values.compactMap(\.archivedCLI)))
    }

    /// A sidebar session (not archived), or a scheduled task's run (archived or not: the app lists those under
    /// Scheduled, not in the sidebar). Archived files are skipped without parsing unless they're a task's run.
    static func read(_ file: URL) -> (record: DesktopSessionRecord?, run: ScheduledRunRecord?, archivedCLI: String?) {
        guard let data = try? Data(contentsOf: file) else { return (nil, nil, nil) }
        let archived = data.range(of: Data("\"isArchived\":true".utf8)) != nil
        let scheduled = data.range(of: Data("\"scheduledTaskId\"".utf8)) != nil
        if archived && !scheduled { return (nil, nil, cliSessionID(in: data)) }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return (nil, nil, nil) }
        if let taskID = object["scheduledTaskId"] as? String, !taskID.isEmpty {
            guard let localID = object["sessionId"] as? String else { return (nil, nil, nil) }
            func date(_ key: String) -> Date {
                (object[key] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) } ?? .distantPast
            }
            return (nil, ScheduledRunRecord(
                taskID: taskID, localID: localID, cliSessionID: object["cliSessionId"] as? String ?? "",
                title: object["title"] as? String ?? "",
                summary: (object["postTurnSummary"] as? [String: Any])?["status_detail"] as? String ?? "",
                outcome: (object["postTurnSummary"] as? [String: Any])?["status_category"] as? String,
                needsAction: (object["postTurnSummary"] as? [String: Any])?["needs_action"] as? String ?? "",
                createdAt: date("createdAt"), lastActivityAt: date("lastActivityAt"),
                archived: object["isArchived"] as? Bool == true), nil)
        }
        return (record(object), nil, nil)
    }

    /// "cliSessionId":"<id>" found without parsing the file (archived sessions are most of them).
    private static func cliSessionID(in data: Data) -> String? {
        guard let key = data.range(of: Data("\"cliSessionId\":\"".utf8)),
              let end = data[key.upperBound...].firstIndex(of: UInt8(ascii: "\"")) else { return nil }
        return String(data: data[key.upperBound..<end], encoding: .utf8)
    }

    private static func record(_ object: [String: Any]) -> DesktopSessionRecord? {
        guard object["isArchived"] as? Bool != true,
              let localID = object["sessionId"] as? String, localID.hasPrefix("local_"),
              let cli = object["cliSessionId"] as? String, !cli.isEmpty else { return nil }
        let cwd = (object["originCwd"] as? String) ?? (object["cwd"] as? String) ?? ""
        let transcript = transcriptPath(cli: cli, cwds: [cwd, object["cwd"] as? String ?? ""])
        func date(_ key: String) -> Date {
            (object[key] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) } ?? .distantPast
        }
        return DesktopSessionRecord(
            localID: localID,
            cliSessionID: cli,
            cwd: cwd,
            title: object["title"] as? String ?? "",
            summary: summary(object, transcript: transcript),
            // Only buttons that reply with their words; app actions ({"action": "commit"}) stay in the app.
            answerActions: answerActions(object, transcript: transcript),
            createdAt: date("createdAt"),
            lastActivityAt: date("lastActivityAt"),
            transcriptPath: transcript,
            // Filled in with the environment's name, icon and colour by the scan.
            environment: (object["envScopeId"] as? String).map {
                SessionEnvironment(id: $0, name: "", icon: nil, color: nil, order: 0)
            }
        )
    }

    /// The sidebar's second line: the app's summary of the last turn; while a turn runs (no summary yet), the
    /// last line of Claude's latest reply, as the sidebar shows it.
    static func summary(_ object: [String: Any], transcript: String) -> String {
        if let detail = (object["postTurnSummary"] as? [String: Any])?["status_detail"] as? String, !detail.isEmpty {
            return detail
        }
        guard let reply = AgentEventReader.lastAssistantText(transcriptPath: transcript) else { return "" }
        let lines = reply.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("```") }
        let markup = CharacterSet(charactersIn: "*_`#>-• ")
        return (lines.last ?? "").trimmingCharacters(in: markup).replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "`", with: "")
    }

    /// The labels of the app's answer buttons under Claude's last message. Only buttons that reply with their words
    /// ({"action": "commit"} ones stay in the app), and only while the box is current: the app can keep an old box
    /// after the user has already written again, so a box with a later prompt in the transcript is ignored.
    static func answerActions(_ object: [String: Any], transcript: String) -> [String] {
        guard let box = object["answerBox"] as? [String: Any], let after = box["afterUuid"] as? String, !after.isEmpty
        else { return [] }
        let labels = (box["actions"] as? [[String: Any]] ?? []).compactMap { $0["label"] as? String }.filter { !$0.isEmpty }
        guard !labels.isEmpty, !transcript.isEmpty, let handle = FileHandle(forReadingAtPath: transcript) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 1_048_576 ? size - 1_048_576 : 0)
        let data = handle.readDataToEndOfFile()
        let marker = Data(after.utf8)
        guard let found = data.range(of: marker, options: .backwards) else { return [] }
        for line in data[found.upperBound...].split(separator: 0x0A) where line.range(of: Data("\"type\":\"user\"".utf8)) != nil {
            guard let entry = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  entry["type"] as? String == "user", entry["isMeta"] as? Bool != true,
                  let message = entry["message"] as? [String: Any] else { continue }
            if message["content"] is String { return [] }
            let blocks = message["content"] as? [[String: Any]] ?? []
            if blocks.contains(where: { $0["type"] as? String == "text" }),
               !blocks.contains(where: { $0["type"] as? String == "tool_result" }) { return [] }
        }
        return labels
    }

    /// Claude Code keeps a session's transcript in ~/.claude/projects/<folder with / and . as ->/<id>.jsonl.
    static func transcriptPath(cli: String, cwds: [String]) -> String {
        let projects = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
        for cwd in cwds where !cwd.isEmpty {
            let folder = cwd.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ".", with: "-")
            let path = projects.appendingPathComponent(folder).appendingPathComponent("\(cli).jsonl").path
            if FileManager.default.fileExists(atPath: path) { return path }
        }
        return ""
    }
}
