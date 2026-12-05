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
    private var known: [String: (modified: Date, record: DesktopSessionRecord?)] = [:]
    private var pending: DispatchWorkItem?
    private let onChange: ([DesktopSessionRecord]) -> Void

    init(onChange: @escaping ([DesktopSessionRecord]) -> Void) {
        self.onChange = onChange
    }

    func start() {
        queue.async {
            self.scan()
            self.watchFolders()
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

    /// Session files sit two levels down: <account>/<organization>/local_<id>.json.
    private func sessionFolders() -> [URL] {
        let fm = FileManager.default
        let accounts = (try? fm.contentsOfDirectory(at: Self.root, includingPropertiesForKeys: nil)) ?? []
        return accounts.flatMap { account in
            ((try? fm.contentsOfDirectory(at: account, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        }
    }

    private func scan() {
        let fm = FileManager.default
        var seen = Set<String>()
        for folder in sessionFolders() {
            let files = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for file in files where file.lastPathComponent.hasPrefix("local_") && file.pathExtension == "json" {
                seen.insert(file.path)
                let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                    ?? .distantPast
                if let cached = known[file.path], cached.modified == modified { continue }
                known[file.path] = (modified, Self.read(file))
            }
        }
        for path in known.keys where !seen.contains(path) { known[path] = nil }
        if sources.count != sessionFolders().count { watchFolders() }
        let environments = SessionEnvironment.load()
        onChange(known.values.compactMap(\.record).map { record in
            guard let env = record.environment, let current = environments[env.id] else { return record }
            return DesktopSessionRecord(localID: record.localID, cliSessionID: record.cliSessionID, cwd: record.cwd,
                                        title: record.title, createdAt: record.createdAt,
                                        lastActivityAt: record.lastActivityAt, transcriptPath: record.transcriptPath,
                                        environment: current)
        })
    }

    /// nil for an archived session (or a file that isn't a session).
    static func read(_ file: URL) -> DesktopSessionRecord? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        if data.range(of: Data("\"isArchived\":true".utf8)) != nil { return nil }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["isArchived"] as? Bool != true,
              let localID = object["sessionId"] as? String, localID.hasPrefix("local_"),
              let cli = object["cliSessionId"] as? String, !cli.isEmpty else { return nil }
        let cwd = (object["originCwd"] as? String) ?? (object["cwd"] as? String) ?? ""
        func date(_ key: String) -> Date {
            (object[key] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) } ?? .distantPast
        }
        return DesktopSessionRecord(
            localID: localID,
            cliSessionID: cli,
            cwd: cwd,
            title: object["title"] as? String ?? "",
            createdAt: date("createdAt"),
            lastActivityAt: date("lastActivityAt"),
            transcriptPath: transcriptPath(cli: cli, cwds: [cwd, object["cwd"] as? String ?? ""]),
            // Filled in with the environment's name, icon and colour by the scan.
            environment: (object["envScopeId"] as? String).map {
                SessionEnvironment(id: $0, name: "", icon: nil, color: nil, order: 0)
            }
        )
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
