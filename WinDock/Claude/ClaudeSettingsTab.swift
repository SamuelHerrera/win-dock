import SwiftUI
import AppKit

/// Settings › Claude: which of the five right-section modes to use, and the agent hooks they need.
struct ClaudeSettingsTab: View {
    @AppStorage(ClaudeSectionMode.settingKey) private var modeRaw = ClaudeSectionMode.off.rawValue
    @ObservedObject private var ui = ClaudeUI.shared
    @State private var hookStatus = AgentHookInstaller.status()
    @State private var hookMessage: String?
    @AppStorage(AgentChip.clickSettingKey) private var chipClick = "app"
    @AppStorage(ChatSession.showStepsKey) private var showSteps = false

    private var mode: ClaudeSectionMode { ClaudeSectionMode(rawValue: modeRaw) ?? .off }

    var body: some View {
        Form {
            Section("Right side of the taskbar") {
                Picker("Show:", selection: $modeRaw) {
                    ForEach(ClaudeSectionMode.allCases) { mode in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(mode.title)
                            Text(mode.summary).font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(mode.rawValue)
                    }
                }
                .pickerStyle(.radioGroup)
                if mode == .hub {
                    Picker("Click a session chip:", selection: $chipClick) {
                        Text("Open it in its app (⌘-click shows the panel)").tag("app")
                        Text("Show its panel (⌘-click opens it in its app)").tag("panel")
                    }
                    Text("Hide (in a chip's menu or panel) only takes the chip off the taskbar until the session does something new. It doesn't archive, stop or delete anything, so it asks no confirmation.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if [.hub, .ask, .panels, .command].contains(mode) {
                    Toggle("Show Claude's in-between notes (\"Checking…\") in Ask answers", isOn: $showSteps)
                    Text("Off: while Claude works you see only what it's running; the answer is just its final reply.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let problem = ui.hotKeyProblem {
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                if mode.usesAgentFeed && !hookStatus.claude {
                    Label("This mode needs the agent hooks below to see your Claude Code sessions.",
                          systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Agent hooks (Ask + sessions, B, C, E)") {
                statusRow("Hook script", ok: hookStatus.script, detail: AgentHookInstaller.scriptURL.path)
                statusRow("Claude Code", ok: hookStatus.claude, detail: "~/.claude/settings.json")
                if AgentHookInstaller.codexInstalled {
                    statusRow("Codex", ok: hookStatus.codex,
                              detail: "~/.codex/hooks.json. Codex asks you to trust new hooks the first time.")
                }
                Text("Each Claude Code or Codex event appends one short line to WinDock's own log, so the taskbar knows which sessions are working, waiting for you, or done. WinDock's own chats are skipped. A backup of each file is kept next to it (.before-windock).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Button(hookStatus.claude ? "Reinstall hooks" : "Install hooks") { run(AgentHookInstaller.install) }
                        .help("Add WinDock's hook to Claude Code and Codex settings (backups are kept)")
                    Button("Remove hooks") { run(AgentHookInstaller.uninstall) }
                        .help("Take WinDock's hook out of Claude Code and Codex settings")
                        .disabled(!hookStatus.claude && !hookStatus.codex && !hookStatus.script)
                    Spacer()
                    if let hookMessage { Text(hookMessage).font(.caption).foregroundStyle(.secondary) }
                }
            }

            Section("Claude Code") {
                LabeledContent("claude command", value: ClaudeCLI.binaryPath ?? "Not found")
                LabeledContent("Chats folder") {
                    Button("Show in Finder") { NSWorkspace.shared.open(ClaudeCLI.chatsDir) }
                    .help("Open the folder where Ask chats run")
                }
                Text("Chats (A, D and the command bar's answers) run `claude -p` with your Claude Code login and no tools. Command-bar tasks run in the chosen project with your usual Claude Code settings. Shortcuts: ⌥Space opens the Ask panel (A), ⌘⇧Space the command bar (E).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .onAppear { hookStatus = AgentHookInstaller.status() }
    }

    private func statusRow(_ title: String, ok: Bool, detail: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: ok ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(ok ? Color.green : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func run(_ action: () throws -> Void) {
        do {
            try action()
            hookMessage = "Done"
        } catch {
            hookMessage = error.localizedDescription
        }
        hookStatus = AgentHookInstaller.status()
        if mode.usesAgentFeed { AgentStatusService.shared.start() }
    }
}
