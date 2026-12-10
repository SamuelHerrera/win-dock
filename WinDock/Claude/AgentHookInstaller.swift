import Foundation

/// Installs the small hook that tells WinDock what Claude Code and Codex sessions are doing.
/// The hook appends one trimmed JSON line per event to agents/events.jsonl; AgentStatusService reads it.
enum AgentHookInstaller {
    static let marker = "windock-agent-hook"
    static var scriptURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/\(marker)")
    }
    static var claudeSettingsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
    }
    static var codexHooksURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/hooks.json")
    }
    static var codexInstalled: Bool {
        FileManager.default.fileExists(atPath: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex").path)
    }

    /// (event, matcher) pairs. PreToolUse only for the tools that stop to ask the user.
    private static let claudeEvents: [(String, String?)] = [
        ("SessionStart", nil), ("UserPromptSubmit", nil), ("PreToolUse", "AskUserQuestion|ExitPlanMode"),
        ("PermissionRequest", nil), ("PostToolUse", nil), ("Notification", nil), ("Stop", nil), ("SessionEnd", nil),
    ]
    private static let codexEvents: [(String, String?)] = [
        ("SessionStart", nil), ("UserPromptSubmit", nil), ("PermissionRequest", nil), ("PostToolUse", nil),
        ("Stop", nil), ("SessionEnd", nil),
    ]

    // Kept short and dependency-free apart from /usr/bin/jq (part of macOS). Payloads are trimmed so a
    // PostToolUse with a large tool result never bloats the log. Never blocks or fails the agent.
    static let script = #"""
    #!/bin/sh
    # WinDock agent hook, installed by WinDock (Settings > Claude). Records one line per Claude Code /
    # Codex hook event so the taskbar can show which agents are working or waiting for you.
    if [ -n "$WINDOCK_CHAT" ] || [ ! -x /usr/bin/jq ]; then cat >/dev/null; exit 0; fi
    dir="$HOME/Library/Application Support/WinDock/agents"
    mkdir -p "$dir" 2>/dev/null
    /usr/bin/jq -c \
      --arg agent "${1:-claude}" --arg host "${__CFBundleIdentifier:-}" \
      --arg hostSession "${CLAUDE_CODE_HOST_SESSION_ID:-}" --arg pid "${CLAUDE_PID:-}" \
      --arg bridge "${CLAUDE_CODEX_BRIDGE:-}" \
      --argjson ts "$(date +%s)" '
      def s: if . == null then "" else tostring end;
      {agent: $agent, host: $host, hostSession: $hostSession, pid: $pid, bridge: $bridge, ts: $ts,
       session: ((.session_id // .thread_id // ."thread-id") | s),
       cwd: (.cwd | s),
       event: ((.hook_event_name // .type) | s),
       ntype: (.notification_type | s),
       message: ((.message | s)[0:300]),
       tool: (.tool_name | s),
       about: (((try (.tool_input.reason // .tool_input.description // .tool_input.command // .tool_input.url // .tool_input.file_path) catch null) | s)[0:300]),
       apps: ((try ([.tool_input.apps[]? | if type == "object" then (.displayName // .name // .bundleId) else . end] | map(s) | join(", ")) catch "") | s),
       question: (((try (.tool_input.questions[0].question // .tool_input.question // .tool_input.plan) catch null) | s)[0:300]),
       last: ((.last_assistant_message // ."last-assistant-message") | s | .[0:300]),
       asks: ((.last_assistant_message // ."last-assistant-message") | s | test("\\?[\\s*_`)\\]\"»]*$")),
       prompt: ((.prompt | s)[0:200]),
       transcript: (.transcript_path | s)}
    ' >> "$dir/events.jsonl" 2>/dev/null
    exit 0
    """#

    struct Status {
        var script: Bool
        var claude: Bool
        var codex: Bool
    }

    static func status() -> Status {
        Status(
            script: FileManager.default.isExecutableFile(atPath: scriptURL.path),
            claude: fileMentionsMarker(claudeSettingsURL),
            codex: fileMentionsMarker(codexHooksURL)
        )
    }

    private static func fileMentionsMarker(_ url: URL) -> Bool {
        (try? String(contentsOf: url, encoding: .utf8))?.contains(marker) ?? false
    }

    /// Rewrites an installed script that is older than this build's (the hooks in settings stay as they are).
    static func refreshScriptIfInstalled() {
        guard FileManager.default.isExecutableFile(atPath: scriptURL.path),
              (try? String(contentsOf: scriptURL, encoding: .utf8)) != script else { return }
        try? script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        AppLogger.shared.info("Agent hook script updated")
    }

    /// Writes the script and adds the hooks to Claude Code (and Codex, if installed). Safe to run again.
    static func install() throws {
        try FileManager.default.createDirectory(at: scriptURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        _ = ClaudeCLI.agentsDir

        try updateHooksFile(claudeSettingsURL, events: claudeEvents, agent: "claude", add: true)
        if codexInstalled {
            try updateHooksFile(codexHooksURL, events: codexEvents, agent: "codex", add: true)
        }
        AppLogger.shared.info("Agent hooks installed")
    }

    /// Takes WinDock's hooks out again; other hooks are left as they are.
    static func uninstall() throws {
        try updateHooksFile(claudeSettingsURL, events: claudeEvents, agent: "claude", add: false)
        if FileManager.default.fileExists(atPath: codexHooksURL.path) {
            try updateHooksFile(codexHooksURL, events: codexEvents, agent: "codex", add: false)
        }
        try? FileManager.default.removeItem(at: scriptURL)
        AppLogger.shared.info("Agent hooks removed")
    }

    private static func updateHooksFile(_ url: URL, events: [(String, String?)], agent: String, add: Bool) throws {
        var root: [String: Any] = [:]
        if let data = try? Data(contentsOf: url), !data.isEmpty {
            guard let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw NSError(domain: "WinDock", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "\(url.path) is not a JSON object"])
            }
            root = parsed
            // One backup of the user's file, taken the first time WinDock changes it.
            let backup = url.appendingPathExtension("before-windock")
            if !FileManager.default.fileExists(atPath: backup.path) {
                try data.write(to: backup)
            }
        } else if !add {
            return
        }

        var hooks = root["hooks"] as? [String: Any] ?? [:]
        let command = "\(scriptURL.path) \(agent)"
        for (event, matcher) in events {
            var groups = (hooks[event] as? [[String: Any]] ?? []).filter { group in
                let entries = group["hooks"] as? [[String: Any]] ?? []
                return !entries.contains { ($0["command"] as? String)?.contains(marker) == true }
            }
            if add {
                var group: [String: Any] = ["hooks": [["type": "command", "command": command, "timeout": 5]]]
                if let matcher { group["matcher"] = matcher }
                groups.append(group)
            }
            hooks[event] = groups.isEmpty ? nil : groups
        }
        root["hooks"] = hooks.isEmpty ? nil : hooks

        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .withoutEscapingSlashes])
        try data.write(to: url, options: .atomic)
    }
}
