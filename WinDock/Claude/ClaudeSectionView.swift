import SwiftUI
import AppKit

private let claudeClay = Color(red: 0.85, green: 0.47, blue: 0.34)

/// The taskbar's right section: one of the five Claude modes, picked in Settings › Claude.
struct ClaudeSectionView: View {
    @ObservedObject private var ui = ClaudeUI.shared

    var body: some View {
        switch ui.mode {
        case .off: EmptyView()
        case .hub:
            HStack(spacing: 6) {
                AgentChipsView(limit: 7, opensPanels: true)
                BackgroundSessionsButton()
                ScheduledButton()
                AskButton()
            }
        case .ask: AskButton()
        case .sessions:
            HStack(spacing: 6) {
                AgentChipsView(limit: 5)
                BackgroundSessionsButton()
            }
        case .inbox:
            HStack(spacing: 6) {
                InboxButton()
                BackgroundSessionsButton()
            }
        case .panels: PanelChatsBar()
        case .command:
            HStack(spacing: 6) {
                AgentChipsView(limit: 3)
                BackgroundSessionsButton()
                CommandFieldButton()
            }
        }
    }
}

/// Ask + sessions: dragging files over a session chip opens its panel, so they can be dropped into its reply
/// box; dropping on the chip itself attaches them too.
struct ChipFileDrop: ViewModifier {
    let session: AgentSession
    let enabled: Bool
    @State private var targeted = false

    func body(content: Content) -> some View {
        if enabled {
            content
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor, lineWidth: targeted ? 1.5 : 0))
                .onDrop(of: ChatAttachments.dropTypes, isTargeted: $targeted) { providers in
                    let id = session.id
                    ChatAttachments.load(providers) { ReplyDrafts.shared.attach($0, to: id) }
                    SessionPanelManager.shared.show(session)
                    return true
                }
                .onChange(of: targeted) { _, now in
                    if now, !SessionPanelManager.shared.isOpen(session.id) { SessionPanelManager.shared.show(session) }
                }
        } else {
            content
        }
    }
}

// MARK: - A · Ask panel

struct AskButton: View {
    @ObservedObject private var ui = ClaudeUI.shared
    @AppStorage("dockSize") private var dockSize: DockSize = .medium
    @State private var dropTargeted = false

    var body: some View {
        Button { ui.toggleAsk() } label: {
            HStack(spacing: 5) {
                Image(systemName: "sparkle").font(.system(size: 11, weight: .bold))
                Text("Ask").font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(claudeClay)
            .padding(.horizontal, 10)
            .frame(height: dockSize.isCompact ? 24 : 28)
            .background(Capsule().fill(claudeClay.opacity(ui.askPresented || dropTargeted ? 0.25 : 0.12)))
            .overlay(Capsule().stroke(claudeClay.opacity(0.6), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("Ask Claude (⌥Space) · drop files or paste images to attach")
        // Dragging files over the button opens the panel, so they can be dropped into the chat;
        // dropping on the button itself attaches them too.
        .onDrop(of: ChatAttachments.dropTypes, isTargeted: $dropTargeted) { providers in
            ChatAttachments.load(providers) { ChatStore.shared.askChat.attach($0) }
            if !ui.askPresented { ui.toggleAsk() }
            return true
        }
        .onChange(of: dropTargeted) { _, targeted in
            if targeted && !ui.askPresented { ui.toggleAsk() }
        }
        .popover(isPresented: $ui.askPresented, arrowEdge: .top) {
            AskPanelView()
        }
    }
}

struct AskPanelView: View {
    @ObservedObject private var chat = ChatStore.shared.askChat

    var body: some View {
        ChatView(chat: chat, title: "Claude", showsContext: true,
                 onNewChat: { chat.reset() },
                 onPopOut: {
                     ClaudeUI.shared.askPresented = false
                     ChatWindowManager.shared.show(chat)
                 },
                 onClose: { ClaudeUI.shared.askPresented = false })
            .frame(width: 380, height: 480)
    }
}

// MARK: - B · Agent sessions as taskbar items

struct AgentStatusIcon: View {
    let state: AgentState
    var size: CGFloat = 10

    var body: some View {
        switch state {
        case .working:
            ProgressView().controlSize(.mini).frame(width: size + 4, height: size + 4)
                .accessibilityLabel("Working")
        case .needsYou:
            Circle().fill(Color.orange).frame(width: size, height: size)
                .accessibilityLabel("Waiting for you")
        case .done:
            Image(systemName: "checkmark").font(.system(size: size, weight: .bold)).foregroundStyle(Color.green)
                .accessibilityLabel("Done")
        case .idle:
            Circle().stroke(Color.secondary.opacity(0.7), lineWidth: 1.2).frame(width: size - 2, height: size - 2)
                .frame(width: size, height: size)
                .accessibilityLabel("Idle")
        }
    }
}

/// A session's environment icon (Claude's own glyph) in its colour, with the status as a badge on its corner:
/// a turning ring while it works, an orange dot when it waits for you, a green check when it's done.
struct SessionChipIcon: View {
    let session: AgentSession
    var size: CGFloat = 20
    @ObservedObject private var bgTracker = BackgroundTaskTracker.shared

    private var tint: Color {
        guard let environment = session.environment else { return .secondary }
        return Self.color(environment.color)
    }

    /// Claude's icon name, and the SF Symbol drawn when Claude's icon font can't be read.
    private var icon: (claude: String?, fallback: String) {
        if let environment = session.environment { return (environment.icon, environment.symbol) }
        if session.isRecent { return ("Clock", "clock") }
        if let driver = session.driver { return (nil, driver.symbol) }
        switch session.hostBundleID {
        case "com.openai.codex": return (nil, "chevron.left.forwardslash.chevron.right")
        case Bundle.main.bundleIdentifier: return (nil, "bolt")
        default: return (nil, "terminal")
        }
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(tint.opacity(session.environment == nil ? 0.12 : 0.2))
            ClaudeIconView(name: icon.claude, fallback: icon.fallback, size: size * 0.68)
                .foregroundStyle(tint)
        }
        .frame(width: size, height: size)
        .overlay(alignment: .bottomTrailing) { badge.offset(x: 3, y: 3) }
        .overlay(alignment: .topTrailing) {
            let tasks = bgTracker.tasks(for: session)
            if !tasks.isEmpty { BackgroundBadge(count: tasks.count).offset(x: 3, y: -4) }
        }
        .accessibilityElement()
        .accessibilityLabel("\(session.project), \(agentStateLabel(session.state))")
    }

    @ViewBuilder
    private var badge: some View {
        let plate = Color(nsColor: .windowBackgroundColor)
        switch session.state {
        case .working:
            SpinnerBadge().background(Circle().fill(plate).padding(-1.5))
        case .needsYou:
            Circle().fill(Color.orange).frame(width: 8, height: 8)
                .overlay(Circle().stroke(plate, lineWidth: 1.5))
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(Color.white, Color.green)
                .background(Circle().fill(plate).padding(-1))
        case .idle:
            EmptyView()
        }
    }

    static func color(_ name: String?) -> Color {
        switch (name ?? "").lowercased() {
        case "red": return .red
        case "orange": return .orange
        case "yellow", "amber": return .yellow
        case "green", "emerald", "lime": return .green
        case "teal", "cyan": return .teal
        case "blue", "sky": return .blue
        case "indigo": return .indigo
        case "purple", "violet": return .purple
        case "pink", "rose", "fuchsia": return .pink
        case "brown": return .brown
        case "gray", "grey", "slate", "neutral": return .gray
        default: return .accentColor
        }
    }
}

/// Claude's "working" spinner: a blue arc turning on a faint track, sized for an icon's corner.
struct SpinnerBadge: View {
    var size: CGFloat = 9
    @State private var spin = false

    var body: some View {
        ZStack {
            Circle().stroke(Self.blue.opacity(0.25), lineWidth: 1.6)
            Circle().trim(from: 0, to: 0.7)
                .stroke(Self.blue, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                .rotationEffect(.degrees(spin ? 360 : 0))
        }
        .frame(width: size, height: size)
        .onAppear {
            withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) { spin = true }
        }
        .accessibilityLabel("Working")
    }

    static let blue = Color(red: 0.29, green: 0.53, blue: 0.95)
}

func agentElapsed(_ from: Date, now: Date) -> String {
    let minutes = Int(now.timeIntervalSince(from) / 60)
    if minutes < 1 { return "just now" }
    if minutes < 60 { return "\(minutes) min" }
    return "\(minutes / 60) h \(minutes % 60) min"
}

func agentStateLabel(_ state: AgentState) -> String {
    switch state {
    case .working: return "Working"
    case .needsYou: return "Waiting for you"
    case .done: return "Done"
    case .idle: return "Idle"
    }
}

struct AgentChipsView: View {
    let limit: Int
    /// Ask + sessions: a click shows the session in a panel instead of switching to its app.
    var opensPanels = false
    @ObservedObject private var service = AgentStatusService.shared
    @AppStorage("dockSize") private var dockSize: DockSize = .medium
    @State private var showOverflow = false

    var body: some View {
        let chips = service.chips
        let groups = Self.groups(chips)
        HStack(spacing: 4) {
            let shown = Self.shown(groups, limit: limit)
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, group in
                // Sessions outside an environment (Claude's Recents, terminals, Codex) come after a divider.
                if index > 0, shown[index - 1].lead.environment != nil, group.lead.environment == nil {
                    Rectangle().fill(Color.primary.opacity(0.18)).frame(width: 1, height: 18).padding(.horizontal, 2)
                }
                AgentChip(session: group.lead, children: group.children, opensPanel: opensPanels,
                          textWidth: groups.count > 4 ? 104 : 150)
                    .modifier(ChipFileDrop(session: group.lead, enabled: opensPanels))
            }
            if groups.count > limit {
                Button { showOverflow.toggle() } label: {
                    Text("+\(groups.count - limit)")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 8)
                        .frame(height: AgentChip.height(dockSize))
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .help("\(groups.count - limit) more session\(groups.count - limit == 1 ? "" : "s")")
                .popover(isPresented: $showOverflow, arrowEdge: .top) { InboxListView() }
            }
        }
        .onAppear { service.start() }
        .onChange(of: chips.map(\.transcriptPath), initial: true) { _, paths in
            BackgroundTaskTracker.shared.watch(Set(paths))
        }
    }
}

/// A chat and the side sessions it started (the Claude app's sidebar nests them under it).
struct ChipGroup: Identifiable {
    let lead: AgentSession
    var children: [AgentSession] = []
    var id: String { lead.id }
    var members: [AgentSession] { [lead] + children }
    /// The most urgent state in the group, and how recently it got there.
    var state: AgentState { members.map(\.state).min() ?? lead.state }
    var stateSince: Date { members.filter { $0.state == state }.map(\.stateSince).max() ?? lead.stateSince }
}

extension AgentChipsView {
    /// Side sessions go under the chat at the top of their chain; one whose parent is archived (or hidden)
    /// keeps its own chip, as the sidebar does.
    static func groups(_ chips: [AgentSession]) -> [ChipGroup] {
        var byLocal: [String: AgentSession] = [:]
        for chip in chips { if let local = chip.desktopLocalID { byLocal[local] = chip } }
        func root(_ s: AgentSession) -> AgentSession {
            var current = s
            var seen: Set<String> = [s.id]
            while let parent = current.parentLocalID.flatMap({ byLocal[$0] }), seen.insert(parent.id).inserted {
                current = parent
            }
            return current
        }
        var groups: [ChipGroup] = []
        var index: [String: Int] = [:]
        let roots = chips.map { root($0) }
        for (chip, top) in zip(chips, roots) where top.id == chip.id {
            index[chip.id] = groups.count
            groups.append(ChipGroup(lead: chip))
        }
        for (chip, top) in zip(chips, roots) where top.id != chip.id {
            if let i = index[top.id] { groups[i].children.append(chip) }
        }
        return groups
    }

    /// With more chats than room, keep the ones that matter (waiting, then working, then the newest done; a
    /// chat counts as its most urgent side session), still drawn in their stable order so chips don't jump.
    static func shown(_ groups: [ChipGroup], limit: Int) -> [ChipGroup] {
        guard groups.count > limit else { return groups }
        let keep = Set(groups.sorted {
            $0.state != $1.state ? $0.state < $1.state : $0.stateSince > $1.stateSince
        }.prefix(limit).map(\.id))
        return groups.filter { keep.contains($0.id) }
    }
}

/// Next to a chat's chip: how many side sessions it started, with the most urgent one's status. A click lists
/// them as chips (the same clicks work there); dragging files over it opens the list too.
struct SubSessionsButton: View {
    let parent: AgentSession
    let children: [AgentSession]
    let opensPanels: Bool
    @AppStorage("dockSize") private var dockSize: DockSize = .medium
    @State private var showList = false
    @State private var dropTargeted = false

    private var urgent: AgentState { children.map(\.state).min() ?? .idle }

    private var help: String {
        let waiting = children.filter { $0.state == .needsYou }.count
        let working = children.filter { $0.state == .working }.count
        var parts = ["\(children.count) side session\(children.count == 1 ? "" : "s") of \(parent.title.isEmpty ? parent.project : parent.title)"]
        if waiting > 0 { parts.append("\(waiting) waiting for you") }
        if working > 0 { parts.append("\(working) working") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        Button { showList.toggle() } label: {
            VStack(spacing: 0) {
                if urgent == .working {
                    AgentStatusIcon(state: .working, size: 6)
                } else {
                    Image(systemName: "chevron.up").font(.system(size: 8, weight: .bold))
                }
                Text("\(children.count)").font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(urgent == .needsYou ? Color.orange : Color.secondary)
            .padding(.horizontal, 5)
            .frame(height: AgentChip.height(dockSize))
            .background(UnevenRoundedRectangle(bottomTrailingRadius: 6, topTrailingRadius: 6)
                .fill(Color.primary.opacity(showList ? 0.1 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
        .onDrop(of: ChatAttachments.dropTypes, isTargeted: $dropTargeted) { _ in false }
        .onChange(of: dropTargeted) { _, now in if now { showList = true } }
        .popover(isPresented: $showList, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(children) { child in
                    AgentChip(session: child, opensPanel: opensPanels, textWidth: 260)
                        .modifier(ChipFileDrop(session: child, enabled: opensPanels))
                }
            }
            .padding(8)
            .focusEffectDisabled()
        }
    }
}

struct AgentChip: View {
    let session: AgentSession
    /// Side sessions this chat started: shown as a chevron and their count at the chip's end.
    var children: [AgentSession] = []
    var opensPanel = false
    var textWidth: CGFloat = 150
    @ObservedObject private var service = AgentStatusService.shared
    @ObservedObject private var panels = SessionPanelManager.shared
    @ObservedObject private var bgTracker = BackgroundTaskTracker.shared
    @AppStorage("dockSize") private var dockSize: DockSize = .medium
    @State private var hovering = false
    @State private var hoveringCard = false
    @State private var showCard = false
    @State private var cardTask: Task<Void, Never>?

    /// Two lines (project, then the session's title) fit in every taskbar size.
    static func height(_ size: DockSize) -> CGFloat { size.isCompact ? 30 : 36 }
    static let clickSettingKey = "agentChipClick"

    /// The session's name on top; the project (environment) and what it was last asked below.
    private var chipTitle: String {
        if !session.title.isEmpty { return session.title }
        if !session.lastPrompt.isEmpty { return session.lastPrompt }
        return session.project
    }

    /// The project, then the same line the Claude app's sidebar shows (its summary of the last turn); terminal
    /// and Codex sessions, which have no summary, show what they were last asked.
    private var chipSubtitle: String {
        var parts = [session.isRecent ? "Recent · \(session.project)" : session.project]
        let line = session.desktopLocalID != nil ? session.summary
            : (session.title.isEmpty ? "" : session.lastPrompt)
        if let first = line.split(whereSeparator: \.isNewline).first { parts.append(String(first)) }
        return parts.joined(separator: " · ")
    }

    private var clickHint: String {
        UserDefaults.standard.string(forKey: Self.clickSettingKey) == "panel"
            ? "Click: panel · ⌘-click: \(ClaudeCLI.openLabel(session))"
            : "Click: \(ClaudeCLI.openLabel(session)) · ⌘-click: panel"
    }

    private var panelOpen: Bool { opensPanel && panels.isOpen(session.id) }

    private var backgroundHelp: String {
        let tasks = bgTracker.tasks(for: session)
        guard !tasks.isEmpty else { return "" }
        return "\nRunning in the background:\n" + backgroundTasksHelp(tasks, now: service.now)
    }

    var body: some View {
        HStack(spacing: 0) {
            mainButton
            if !children.isEmpty {
                Rectangle().fill(Color.primary.opacity(0.18)).frame(width: 1, height: Self.height(dockSize) - 14)
                SubSessionsButton(parent: session, children: children, opensPanels: opensPanel)
            }
        }
        .background(RoundedRectangle(cornerRadius: 6).fill(background))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(border, lineWidth: 1))
        .opacity(session.isRecent && session.state == .idle ? 0.75 : 1)
    }

    private var mainButton: some View {
        Button(action: click) {
            HStack(spacing: 7) {
                SessionChipIcon(session: session)
                VStack(alignment: .leading, spacing: 0) {
                    Text(chipTitle)
                        .font(.system(size: 11.5, weight: session.state == .needsYou ? .bold : .semibold))
                        .foregroundStyle(session.isRecent ? Color.secondary : Color.primary)
                    Text(chipSubtitle)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .frame(maxWidth: textWidth, alignment: .leading)
            }
            .padding(.leading, 6)
            .padding(.trailing, 8)
            .frame(height: Self.height(dockSize))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(opensPanel ? "\(session.project): \(session.subtitle)\(backgroundHelp)\n\(clickHint)" : "")
        .accessibilityLabel("\(session.project), \(session.subtitle), \(agentStateLabel(session.state))")
        .onHover { hovering = $0; if !opensPanel { updateCard() } }
        .popover(isPresented: $showCard, arrowEdge: .top) {
            AgentCard(session: session, onClose: { showCard = false })
                .onHover { hoveringCard = $0; updateCard() }
        }
        .contextMenu {
            if opensPanel {
                Button(panelOpen ? "Close panel" : "Show panel") { panels.toggle(session) }
            }
            Button(ClaudeCLI.openLabel(session)) { service.open(session) }
            Button("Open folder") { service.openFolder(session) }
                .disabled(session.cwd.isEmpty)
            Divider()
            Button("Hide from taskbar") {
                panels.hide(session.id)
                service.dismiss(session)
            }
        }
    }

    /// Ask + sessions: a click does what Settings says (open in the app by default), ⌘-click the other.
    private func click() {
        let panelFirst = UserDefaults.standard.string(forKey: Self.clickSettingKey) == "panel"
        // The click's own flags (the live keyboard state can miss a ⌘ held only for the click).
        let flags = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
        let command = flags.contains(.command)
        if opensPanel && panelFirst != command {
            panels.toggle(session)
        } else {
            service.open(session)
        }
    }

    private var border: Color {
        if session.state == .needsYou || children.contains(where: { $0.state == .needsYou }) {
            return Color.orange.opacity(0.8)
        }
        if panelOpen { return Color.primary.opacity(0.35) }
        return Color.clear
    }

    private var background: Color {
        switch session.state {
        case .needsYou: return Color.orange.opacity(0.16)
        case .working: return Color.primary.opacity(0.08)
        case .done, .idle: return Color.primary.opacity(0.05)
        }
    }

    private func updateCard() {
        cardTask?.cancel()
        let wanted = hovering || hoveringCard
        cardTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(wanted ? 400 : 250))
            guard !Task.isCancelled else { return }
            showCard = hovering || hoveringCard
        }
    }
}

struct AgentCard: View {
    let session: AgentSession
    var onClose: (() -> Void)? = nil
    @ObservedObject private var service = AgentStatusService.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(session.project).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Spacer()
                Text("\(session.hostName) · \(agentElapsed(session.firstActivity, now: service.now))")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                AgentStatusIcon(state: session.state, size: 9)
                Text(agentStateLabel(session.state)).font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(session.state == .needsYou ? Color.orange : Color.secondary)
            }
            if !session.detail.isEmpty {
                Text(MessageBubble.markdown(session.detail))
                    .font(.system(size: 12))
                    .lineLimit(6)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
            }
            HStack(spacing: 6) {
                Button("Open session") {
                    onClose?()
                    service.open(session)
                }
                .help(ClaudeCLI.openLabel(session))
                .buttonStyle(.borderedProminent)
                .tint(claudeClay)
                Button("Hide") {
                    onClose?()
                    service.dismiss(session)
                }
                .help("Take it off the taskbar until the session does something new. Nothing is archived or stopped.")
                .buttonStyle(.bordered)
            }
            .controlSize(.small)
        }
        .padding(12)
        .frame(width: 300)
    }
}

// MARK: - C · Agent inbox

struct InboxButton: View {
    @ObservedObject private var service = AgentStatusService.shared
    @State private var showList = false

    var body: some View {
        let count = service.needsYouCount
        Button { showList.toggle() } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "tray")
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 32, height: 26)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(showList ? 0.14 : 0.06)))
                if count > 0 && !service.isMuted {
                    Text("\(count)")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.black)
                        .frame(minWidth: 14, minHeight: 14)
                        .background(Circle().fill(Color.orange))
                        .offset(x: 4, y: -3)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(count > 0 ? "\(count) agent\(count == 1 ? "" : "s") waiting for you" : "Agents")
        .accessibilityLabel(count > 0 ? "Agents, \(count) waiting for you" : "Agents")
        .popover(isPresented: $showList, arrowEdge: .top) { InboxListView(onOpen: { showList = false }) }
        .onAppear { service.start() }
    }
}

struct InboxListView: View {
    var onOpen: (() -> Void)? = nil
    @ObservedObject private var service = AgentStatusService.shared
    @State private var showDone = false

    var body: some View {
        let waiting = service.list(.needsYou)
        let working = service.list(.working)
        let done = service.list(.done)
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Agents").font(.system(size: 14, weight: .semibold))
                Spacer()
                if service.isMuted {
                    Button("Unmute") { service.mute(for: 0) }.controlSize(.small)
                        .help("Show the waiting count again")
                } else {
                    Button("Mute 1 h") { service.mute(for: 3600) }.controlSize(.small)
                        .help("Hide the count for an hour; the list still fills")
                }
            }
            .padding(12)
            Divider()
            // An explicit height (the popover resizes to it), up to a limit; past that the list scrolls.
            ScrollView { rows(waiting: waiting, working: working, done: done) }
                .frame(height: listHeight(waiting: waiting, working: working, done: done))
        }
        .frame(width: 380)
        .onAppear { service.start() }
    }

    private func rows(waiting: [AgentSession], working: [AgentSession], done: [AgentSession]) -> some View {
                VStack(alignment: .leading, spacing: 4) {
                    if waiting.isEmpty && working.isEmpty && done.isEmpty {
                        emptyState
                    }
                    if !waiting.isEmpty {
                        sectionTitle("NEEDS YOU · \(waiting.count)", color: .orange)
                        ForEach(waiting) { InboxRow(session: $0, prominent: true, onOpen: onOpen) }
                    }
                    if !working.isEmpty {
                        sectionTitle("WORKING · \(working.count)", color: .secondary)
                        ForEach(working) { InboxRow(session: $0, prominent: false, onOpen: onOpen) }
                    }
                    if !done.isEmpty {
                        Button { showDone.toggle() } label: {
                            HStack {
                                Text("DONE TODAY · \(done.count)")
                                Spacer()
                                Text(showDone ? "Hide" : "Show")
                            }
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                            .padding(.top, 10)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(showDone ? "Hide the sessions finished today" : "Show the sessions finished today")
                        if showDone {
                            ForEach(done) { InboxRow(session: $0, prominent: false, onOpen: onOpen) }
                        }
                    }
                }
                .padding(10)
    }

    private func listHeight(waiting: [AgentSession], working: [AgentSession], done: [AgentSession]) -> CGFloat {
        func rowsHeight(_ rows: [AgentSession]) -> CGFloat {
            rows.reduce(0) { $0 + ($1.detail.isEmpty ? 42 : 66) + 4 }
        }
        if waiting.isEmpty && working.isEmpty && done.isEmpty { return 90 }
        var height: CGFloat = 20
        if !waiting.isEmpty { height += 26 + rowsHeight(waiting) }
        if !working.isEmpty { height += 26 + rowsHeight(working) }
        if !done.isEmpty { height += 30 + (showDone ? rowsHeight(done) : 0) }
        return min(height, 460)
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("No agent activity yet today.").font(.system(size: 12, weight: .semibold))
            if !AgentHookInstaller.status().claude {
                Text("Install the agent hooks in Settings › Claude so Claude Code and Codex report here.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
        .padding(8)
    }

    private func sectionTitle(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 4)
            .padding(.top, 8)
    }
}

struct InboxRow: View {
    let session: AgentSession
    let prominent: Bool
    var onOpen: (() -> Void)? = nil
    @ObservedObject private var service = AgentStatusService.shared

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            AgentStatusIcon(state: session.state, size: 9).padding(.top, 3)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(session.project).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Text(session.hostName).font(.system(size: 11)).foregroundStyle(.secondary)
                    Spacer()
                    Text(agentElapsed(session.stateSince, now: service.now))
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                if !session.detail.isEmpty {
                    Text(MessageBubble.markdown(session.detail)).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Button("Open") {
                onOpen?()
                service.open(session)
            }
            .help(ClaudeCLI.openLabel(session))
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
            .tint(prominent ? claudeClay : .gray)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(prominent ? 0.07 : 0.03)))
        .contextMenu {
            Button("Open folder") { service.openFolder(session) }.disabled(session.cwd.isEmpty)
                .help("Show the session's folder in Finder")
            Button("Hide") { service.dismiss(session) }
                .help("Take it off the taskbar until the session does something new. Nothing is archived or stopped.")
        }
    }
}

// MARK: - D · Chats as docked panels

struct PanelChatsBar: View {
    @ObservedObject private var store = ChatStore.shared
    @ObservedObject private var panels = ChatPanelManager.shared

    var body: some View {
        HStack(spacing: 4) {
            ForEach(store.panelChats) { chat in
                PanelChip(chat: chat, isOpen: panels.openIDs.contains(chat.id))
            }
            Button {
                let chat = store.newPanelChat()
                panels.show(chat)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 26, height: 24)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.08)))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("New chat")
            .accessibilityLabel("New chat")
        }
    }
}

struct PanelChip: View {
    @ObservedObject var chat: ChatSession
    let isOpen: Bool

    var body: some View {
        HStack(spacing: 4) {
            if chat.isStreaming { ProgressView().controlSize(.mini) }
            Text(chat.title)
                .font(.system(size: 12, weight: isOpen ? .semibold : .regular))
                .lineLimit(1)
                .frame(maxWidth: 120)
        }
        .padding(.horizontal, 9)
        .frame(height: 24)
        .background(RoundedRectangle(cornerRadius: 6).fill(isOpen ? claudeClay.opacity(0.2) : Color.primary.opacity(0.08)))
        .overlay(alignment: .bottom) {
            Capsule().fill(isOpen ? claudeClay : Color.clear).frame(width: 16, height: 2)
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { rename() }
        .onTapGesture { ChatPanelManager.shared.toggle(chat) }
        .help("\(chat.title) — click to open or minimize, double-click to rename")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(chat.title)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { ChatPanelManager.shared.toggle(chat) }
        .contextMenu {
            Button(isOpen ? "Minimize" : "Open") { ChatPanelManager.shared.toggle(chat) }
            Button("Rename…") { rename() }
            Button("Open in a window") { ChatPanelManager.shared.popOut(chat) }
            Button("Continue in Claude Code") { chat.continueInClaudeCode() }
                .disabled(chat.claudeSessionID == nil)
            Divider()
            Button("Delete chat") {
                ChatPanelManager.shared.remove(chat)
                ChatStore.shared.delete(chat)
            }
        }
    }

    private func rename() {
        let alert = NSAlert()
        alert.messageText = "Rename chat"
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = chat.title
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            ChatStore.shared.rename(chat, to: field.stringValue)
        }
    }
}

// MARK: - E · Command bar

struct CommandFieldButton: View {
    @ObservedObject private var ui = ClaudeUI.shared

    var body: some View {
        Button { ui.toggleCommand() } label: {
            HStack(spacing: 7) {
                Image(systemName: "sparkle").font(.system(size: 10, weight: .bold)).foregroundStyle(claudeClay)
                Text("Ask or do…").font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Text("⌘⇧Space").font(.system(size: 10)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10)
            .frame(width: 220, height: 24)
            .background(Capsule().fill(Color.primary.opacity(0.06)))
            .overlay(Capsule().stroke(claudeClay.opacity(ui.commandPresented ? 0.9 : 0.45), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("Ask Claude, open an app, or start a Claude Code task (⌘⇧Space)")
        .popover(isPresented: $ui.commandPresented, arrowEdge: .top) {
            CommandPopover(chat: ui.commandChat)
        }
    }
}

enum CommandChoice: Identifiable {
    case task(URL)
    case answer
    case app(InstalledApp)
    case settings

    var id: String {
        switch self {
        case .task(let url): return "task:\(url.path)"
        case .answer: return "answer"
        case .app(let app): return "app:\(app.id)"
        case .settings: return "settings"
        }
    }
}

struct CommandPopover: View {
    @ObservedObject var chat: ChatSession
    @ObservedObject private var projects = ProjectFinder.shared
    @ObservedObject private var apps = InstalledAppsService.shared
    @State private var text = ""
    @State private var chosenProject: URL?
    @FocusState private var focused: Bool

    var body: some View {
        let choices = Self.choices(for: text, chosenProject: chosenProject, projects: projects, apps: apps.apps)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "sparkle").foregroundStyle(claudeClay)
                TextField("Ask or do…", text: $text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .focused($focused)
                    .onSubmit { if let first = choices.first { run(first) } }
                // ⌘↵ always answers here.
                Button("") { run(.answer) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .opacity(0)
                    .frame(width: 0, height: 0)
            }
            .padding(12)
            Divider()
            if !chat.messages.isEmpty && (text.isEmpty || chat.isStreaming) {
                ChatTranscript(chat: chat, placeholder: "")
                    .frame(height: 260)
            } else if choices.isEmpty {
                Text("Type a question, an app to open, or a task for Claude Code (name the project).")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .padding(12)
            } else {
                VStack(spacing: 2) {
                    ForEach(Array(choices.enumerated()), id: \.element.id) { index, choice in
                        choiceRow(choice, isFirst: index == 0)
                    }
                }
                .padding(6)
                if choices.contains(where: { if case .task = $0 { return true } else { return false } }) {
                    projectPicker(current: Self.taskProject(in: choices))
                }
            }
        }
        .frame(width: 400)
        .onAppear {
            focused = true
            projects.refresh()
            if apps.apps.isEmpty { apps.refresh() }
        }
        .onExitCommand { ClaudeUI.shared.commandPresented = false }
    }

    private func choiceRow(_ choice: CommandChoice, isFirst: Bool) -> some View {
        Button { run(choice) } label: {
            HStack(spacing: 10) {
                Image(systemName: Self.symbol(choice)).frame(width: 18)
                    .foregroundStyle(isFirst ? claudeClay : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(Self.title(choice)).font(.system(size: 13, weight: isFirst ? .semibold : .regular))
                    Text(Self.subtitle(choice)).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
                if isFirst {
                    Text("↵").font(.system(size: 11)).foregroundStyle(.secondary)
                } else if case .answer = choice {
                    Text("⌘↵").font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(isFirst ? claudeClay.opacity(0.14) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(Self.title(choice)): \(Self.subtitle(choice))")
    }

    private func projectPicker(current: URL?) -> some View {
        HStack(spacing: 6) {
            Text("Project:").font(.system(size: 11)).foregroundStyle(.secondary)
            Menu(current?.lastPathComponent ?? "Choose") {
                ForEach(projects.candidates, id: \.path) { url in
                    Button(url.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")) { chosenProject = url }
                }
            }
            .help("The project folder the task runs in")
            .menuStyle(.borderlessButton)
            .fixedSize()
            .font(.system(size: 11))
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
    }

    private func run(_ choice: CommandChoice) {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        switch choice {
        case .answer:
            text = ""
            chat.send(prompt)
        case .task(let url):
            AgentTaskRunner.run(prompt: prompt, in: url)
            ClaudeUI.shared.commandPresented = false
        case .app(let app):
            InstalledAppsService.shared.launch(app)
            ClaudeUI.shared.commandPresented = false
        case .settings:
            ClaudeUI.shared.commandPresented = false
            SettingsHelper.shared.requestOpenSettings()
        }
    }

    // MARK: Choosing

    static func taskProject(in choices: [CommandChoice]) -> URL? {
        for choice in choices { if case .task(let url) = choice { return url } }
        return nil
    }

    static func choices(for raw: String, chosenProject: URL?, projects: ProjectFinder, apps: [InstalledApp]) -> [CommandChoice] {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        let lower = text.lowercased()
        let openVerbs = ["open ", "launch ", "abrir ", "abre "]
        let wantsOpen = openVerbs.contains { lower.hasPrefix($0) }
        let app = matchApp(lower, wantsOpen: wantsOpen, apps: apps)
        let matched = chosenProject ?? projects.match(lower)

        var result: [CommandChoice] = []
        if wantsOpen, let app { result.append(.app(app)) }
        if let matched { result.append(.task(matched)) }
        result.append(.answer)
        if matched == nil, let fallback = projects.defaultProject { result.append(.task(fallback)) }
        if !wantsOpen, let app { result.append(.app(app)) }
        if lower.contains("setting") || lower.contains("ajuste") || lower.contains("windock") { result.append(.settings) }
        return Array(result.prefix(4))
    }

    static func matchApp(_ lower: String, wantsOpen: Bool, apps: [InstalledApp]) -> InstalledApp? {
        if wantsOpen, let space = lower.firstIndex(of: " ") {
            let rest = lower[lower.index(after: space)...].trimmingCharacters(in: .whitespaces)
            if !rest.isEmpty, let app = apps.first(where: { $0.name.lowercased().hasPrefix(rest) }) { return app }
        }
        return apps.filter { $0.name.count >= 4 && lower.contains($0.name.lowercased()) }
            .max { $0.name.count < $1.name.count }
    }

    static func symbol(_ choice: CommandChoice) -> String {
        switch choice {
        case .task: return "terminal"
        case .answer: return "text.bubble"
        case .app: return "app"
        case .settings: return "gearshape"
        }
    }

    static func title(_ choice: CommandChoice) -> String {
        switch choice {
        case .task(let url): return "Run in \(url.lastPathComponent) with Claude Code"
        case .answer: return "Answer here"
        case .app(let app): return "Open \(app.name)"
        case .settings: return "Open WinDock settings"
        }
    }

    static func subtitle(_ choice: CommandChoice) -> String {
        switch choice {
        case .task: return "Starts an agent task in the background; it shows up as a chip"
        case .answer: return "Quick reply in this popover"
        case .app: return "App match"
        case .settings: return "Settings match"
        }
    }
}

/// Projects the command bar can run tasks in: folders of recent agent sessions, then git repos under ~/Work.
@MainActor
final class ProjectFinder: ObservableObject {
    static let shared = ProjectFinder()
    @Published private(set) var repos: [URL] = []
    private var scanning = false

    func refresh() {
        guard !scanning else { return }
        scanning = true
        Task.detached(priority: .utility) {
            let found = Self.scanRepos()
            await MainActor.run {
                self.repos = found
                self.scanning = false
            }
        }
    }

    var recent: [URL] {
        let chats = ClaudeCLI.chatsDir.path
        let home = NSHomeDirectory()
        var seen = Set<String>()
        return AgentStatusService.shared.sessions.values
            .sorted { $0.updatedAt > $1.updatedAt }
            .map(\.cwd)
            .filter { !$0.isEmpty && $0 != home && !$0.hasPrefix(chats) && seen.insert($0).inserted }
            .filter { FileManager.default.fileExists(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    var candidates: [URL] {
        var seen = Set<String>()
        return (recent + repos).filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    var defaultProject: URL? { candidates.first }

    /// A project whose folder name appears in the text ("win-dock", "windock", "sat taxes").
    func match(_ lower: String) -> URL? {
        let squashed = Self.squash(lower)
        return candidates
            .filter { url in
                let name = Self.squash(url.lastPathComponent.lowercased())
                return name.count >= 3 && squashed.contains(name)
            }
            .max { $0.lastPathComponent.count < $1.lastPathComponent.count }
    }

    nonisolated static func squash(_ s: String) -> String {
        String(s.filter { $0.isLetter || $0.isNumber })
    }

    nonisolated static func scanRepos() -> [URL] {
        let fm = FileManager.default
        let work = fm.homeDirectoryForCurrentUser.appendingPathComponent("Work")
        var found: [URL] = []
        func children(_ url: URL) -> [URL] {
            ((try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey],
                                          options: [.skipsHiddenFiles])) ?? [])
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        }
        for level1 in children(work) {
            if fm.fileExists(atPath: level1.appendingPathComponent(".git").path) { found.append(level1); continue }
            for level2 in children(level1) where fm.fileExists(atPath: level2.appendingPathComponent(".git").path) {
                found.append(level2)
            }
        }
        return found.sorted { $0.lastPathComponent.lowercased() < $1.lastPathComponent.lowercased() }
    }
}

/// Starts a headless Claude Code task (`claude -p`) in a project, for the command bar.
/// It runs with the user's own Claude Code settings; its hook events turn it into a chip.
enum AgentTaskRunner {
    @MainActor
    /// `resume`: a reply to an earlier task, continuing its Claude Code session.
    static func run(prompt: String, in directory: URL, resume: String? = nil) {
        guard let binary = ClaudeCLI.binaryPath else {
            AppLogger.shared.error("Command bar: no claude binary found")
            return
        }
        let sessionID = resume ?? UUID().uuidString.lowercased()
        let outputURL = ClaudeCLI.tasksDir.appendingPathComponent("\(sessionID).json")
        FileManager.default.createFile(atPath: outputURL.path, contents: nil)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["-p", prompt, resume == nil ? "--session-id" : "--resume", sessionID,
                             "--output-format", "json"]
        process.currentDirectoryURL = directory
        process.environment = ClaudeCLI.environment(chat: false)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle(forWritingAtPath: outputURL.path)
        let errors = Pipe()
        process.standardError = errors
        process.terminationHandler = { finished in
            let stderr = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            var detail = "Finished"
            if let data = try? Data(contentsOf: outputURL),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let result = object["result"] as? String, !result.isEmpty {
                detail = String(result.prefix(300))
            }
            if finished.terminationStatus != 0 {
                let reason = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                detail = "Failed: " + (reason.isEmpty ? "exit status \(finished.terminationStatus)" : String(reason.suffix(240)))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                MainActor.assumeIsolated {
                    AgentStatusService.shared.markTaskEnded(sessionID: sessionID, detail: detail)
                }
            }
        }
        AgentStatusService.shared.start()
        do {
            try process.run()
            AgentStatusService.shared.addPendingTask(sessionID: sessionID, cwd: directory.path, prompt: prompt)
            AppLogger.shared.info("Command bar task \(sessionID) started in \(directory.path)")
        } catch {
            AppLogger.shared.error("Command bar task failed to start", error: error)
        }
    }
}
