import AppKit

/// What the taskbar's right section shows. One mode at a time, picked in Settings › Claude.
enum ClaudeSectionMode: String, CaseIterable, Identifiable {
    case off, hub, ask, sessions, inbox, panels, command

    static let settingKey = "claudeSectionMode"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: return "Off"
        case .hub: return "Ask + agent sessions"
        case .ask: return "A · Ask panel"
        case .sessions: return "B · Agent sessions as taskbar items"
        case .inbox: return "C · Agent inbox"
        case .panels: return "D · Chats as docked panels"
        case .command: return "E · Command bar"
        }
    }

    var summary: String {
        switch self {
        case .off: return "Nothing on the right of the taskbar."
        case .hub: return "The Ask button (⌥Space), plus a chip per Claude Code / Codex session with its title. Click a chip to read the session in a panel; open it in its app from there."
        case .ask: return "An Ask button (⌥Space) opens a quick chat with the front window as context."
        case .sessions: return "Each Claude Code / Codex session that is working, waiting for you or just finished gets a chip."
        case .inbox: return "One button with a count of agents waiting for you; click for the list."
        case .panels: return "Named chats as chips; each opens as a panel above the taskbar, like windows."
        case .command: return "A field (⌘⇧Space) to ask, open an app, or start a Claude Code task in a project."
        }
    }

    /// Modes fed by the Claude Code / Codex hooks.
    var usesAgentFeed: Bool { self == .hub || self == .sessions || self == .inbox || self == .command }

    static var current: ClaudeSectionMode {
        ClaudeSectionMode(rawValue: UserDefaults.standard.string(forKey: settingKey) ?? "") ?? .off
    }
}

/// Finding and running the `claude` command line, and opening agent sessions.
enum ClaudeCLI {
    static let supportDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/WinDock", isDirectory: true)
    /// Working folder of the chats (A, D, E's "answer here"), so their sessions stay out of real projects.
    static var chatsDir: URL { ensure(supportDir.appendingPathComponent("Chats", isDirectory: true)) }
    static var tasksDir: URL { ensure(supportDir.appendingPathComponent("Tasks", isDirectory: true)) }
    static var agentsDir: URL { ensure(supportDir.appendingPathComponent("agents", isDirectory: true)) }

    private static func ensure(_ url: URL) -> URL {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The `claude` binary. WinDock starts from launchd with a bare PATH, so look in the usual places.
    static let binaryPath: String? = {
        let home = NSHomeDirectory()
        let candidates = ["\(home)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude",
                          "\(home)/.claude/local/claude"]
        if let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            return found
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", "command -v claude"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        p.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return out.isEmpty ? nil : out
    }()

    /// Environment for child `claude` processes: a usable PATH, and none of a parent Claude session's variables.
    static func environment(chat: Bool) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        let extra = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        env["PATH"] = (extra + [env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"]).joined(separator: ":")
        for key in env.keys where key.hasPrefix("CLAUDE_CODE_") || key == "CLAUDECODE" || key == "CLAUDE_PID" {
            env[key] = nil
        }
        // Chats are not agent work: the WinDock hook ignores them, so they never show as session chips.
        if chat { env["WINDOCK_CHAT"] = "1" } else { env["WINDOCK_CHAT"] = nil }
        // The hook tells WinDock's own tasks from other programs' sessions by this.
        env["__CFBundleIdentifier"] = Bundle.main.bundleIdentifier
        return env
    }

    static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Runs `command` in the terminal chosen in Settings (Ghostty or Terminal), in `directory`.
    static func runInTerminal(_ command: String, directory: String) {
        let terminal = UserDefaults.standard.string(forKey: "defaultTerminal") ?? "com.apple.Terminal"
        if terminal == "com.mitchellh.ghostty",
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: terminal) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            p.arguments = ["-na", url.path, "--args", "--working-directory=\(directory)",
                           "-e", "/bin/zsh", "-lc", command]
            do { try p.run() } catch { AppLogger.shared.error("Ghostty launch failed", error: error) }
            return
        }
        let full = "cd \(shellQuote(directory)) && \(command)"
        let escaped = full.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let script = "tell application \"Terminal\"\nactivate\ndo script \"\(escaped)\"\nend tell"
        var error: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&error)
        if let error { AppLogger.shared.error("Terminal launch failed: \(error)") }
    }

    /// The button label for opening a session where it runs.
    static func openLabel(_ session: AgentSession) -> String {
        if session.isReadOnly { return "Show conversation" }
        if session.hostSessionID?.hasPrefix("local_") == true { return "Open in Claude" }
        switch session.hostBundleID {
        case "com.openai.codex": return "Open in Codex"
        case "com.mitchellh.ghostty": return "Open in Ghostty"
        case "com.apple.Terminal": return "Open in Terminal"
        default: return session.agent == .claude ? "Resume in terminal" : "Open"
        }
    }

    /// Opens a Claude Code chat session (from `claude -p`) interactively in the terminal.
    static func continueInTerminal(sessionID: String, directory: String) {
        runInTerminal("claude --resume \(shellQuote(sessionID))", directory: directory)
    }

    /// Brings up the place an agent session runs: the exact Claude desktop session, the terminal or Codex app,
    /// or, for a headless task WinDock started, an interactive resume in the terminal.
    static func open(_ session: AgentSession) {
        // Something else drives it: resuming it here would interfere, so only show it.
        if session.isReadOnly {
            Task { @MainActor in SessionPanelManager.shared.show(session) }
            return
        }
        if let host = session.hostSessionID, host.hasPrefix("local_"),
           let url = URL(string: "claude://code/continue?session=\(host)") {
            NSWorkspace.shared.open(url)
            return
        }
        let ownBundle = Bundle.main.bundleIdentifier
        if session.agent == .claude, session.hostBundleID == nil || session.hostBundleID == ownBundle {
            continueInTerminal(sessionID: session.sessionID, directory: session.cwd)
            return
        }
        if let bundleID = session.hostBundleID {
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
                app.activate()
            } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            }
        }
    }
}
