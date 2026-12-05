import SwiftUI
import AppKit

/// One run of a scheduled task: a Claude app session started by the task (the file carries scheduledTaskId).
struct ScheduledRunRecord: Equatable, Identifiable {
    let taskID: String
    let localID: String
    let cliSessionID: String
    let title: String
    let summary: String
    /// Claude's own verdict on the run's last turn (postTurnSummary.status_category): completed, review_ready,
    /// blocked, need_input or failed; nil when it recorded none.
    let outcome: String?
    let needsAction: String
    let createdAt: Date
    let lastActivityAt: Date
    let archived: Bool
    var id: String { localID }

    /// Icon, colour and words for the outcome, as honest as the record allows.
    var outcomeStyle: (symbol: String, color: Color, label: String) {
        switch outcome {
        case "completed": return ("checkmark.circle.fill", .green, "Completed")
        case "review_ready": return ("eye.circle.fill", .blue, "Ready for review")
        case "blocked", "need_input": return ("exclamationmark.circle.fill", .orange, "Needs you")
        case "failed": return ("xmark.circle.fill", .red, "Failed")
        default: return ("clock", .secondary, "No outcome recorded")
        }
    }
}

/// A Claude app scheduled task (Scheduled in the app), as its scheduled-tasks.json keeps it, with its runs.
struct ScheduledTaskRecord: Equatable, Identifiable {
    let id: String
    let name: String
    let description: String
    let cron: String?
    let fireAt: Date?
    let enabled: Bool
    let lastRunAt: Date?
    let cwd: String
    let promptPath: String
    /// The task's permission mode in the app ("bypassPermissions" = Skip all approvals).
    let permissionMode: String
    var runs: [ScheduledRunRecord] = []

    var isOneTime: Bool { cron == nil && fireAt != nil }

    /// What the status pill says. "Ran" only when the app recorded a run; a one-time task with no run is "Missed".
    var status: (text: String, color: Color) {
        let ran = lastRunAt != nil || !runs.isEmpty
        if isOneTime {
            if nextRun != nil { return ("Scheduled", .green) }
            return ran ? ("Ran", .secondary) : ("Missed", .orange)
        }
        if !enabled { return ("Paused", .secondary) }
        return nextRun != nil ? ("On", .green) : ("On", .secondary)
    }

    /// The prompt itself: SKILL.md without its front matter.
    var instructions: String {
        guard !promptPath.isEmpty, let text = try? String(contentsOfFile: promptPath, encoding: .utf8) else { return "" }
        guard text.hasPrefix("---"), let end = text.range(of: "\n---", range: text.index(text.startIndex, offsetBy: 3)..<text.endIndex)
        else { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        return text[end.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var approvalsText: String {
        switch permissionMode {
        case "bypassPermissions": return "Skip all approvals"
        case "acceptEdits": return "Accept edits"
        case "plan": return "Plan only"
        case "auto": return "Auto"
        case "", "default": return "Ask for approvals"
        default: return permissionMode
        }
    }
    var nextRun: Date? {
        guard enabled else { return nil }
        if let cron { return CronSchedule(cron)?.next(after: Date()) }
        if let fireAt, fireAt > Date() { return fireAt }
        return nil
    }
    /// Newest first: upcoming, then most recently run.
    var sortDate: Date { nextRun ?? lastRunAt ?? fireAt ?? .distantPast }

    /// "Every day at 9:00", "Once, Dec 1 at 12:00"…
    var scheduleText: String {
        if let cron { return CronSchedule(cron)?.description ?? "cron \(cron)" }
        if let fireAt { return lastRunAt == nil ? "Once, \(Self.dayTime(fireAt))" : "Ran once, \(Self.dayTime(fireAt))" }
        return "Manual"
    }

    static func dayTime(_ date: Date) -> String {
        let calendar = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDateInToday(date) { return "today \(time)" }
        if calendar.isDateInTomorrow(date) { return "tomorrow \(time)" }
        if calendar.isDateInYesterday(date) { return "yesterday \(time)" }
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate(calendar.isDate(date, equalTo: Date(), toGranularity: .year) ? "MMMd" : "MMMdyyyy")
        return "\(f.string(from: date)), \(time)"
    }

    /// <account>/<org>/scheduled-tasks.json, written by the Claude app.
    static func load(_ url: URL) -> [ScheduledTaskRecord] {
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tasks = root["scheduledTasks"] as? [[String: Any]] else { return [] }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return tasks.compactMap { task in
            guard let id = task["id"] as? String else { return nil }
            let path = task["filePath"] as? String ?? ""
            let front = frontMatter(path)
            return ScheduledTaskRecord(
                id: id,
                name: (task["displayName"] as? String) ?? (task["title"] as? String) ?? front["name"] ?? id,
                description: front["description"] ?? "",
                cron: (task["cronExpression"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                fireAt: (task["fireAt"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) },
                enabled: task["enabled"] as? Bool ?? true,
                lastRunAt: (task["lastRunAt"] as? String).flatMap { iso.date(from: $0) },
                cwd: task["cwd"] as? String ?? "",
                promptPath: path,
                permissionMode: task["permissionMode"] as? String ?? "")
        }
    }

    /// name: and description: from the SKILL.md front matter.
    private static func frontMatter(_ path: String) -> [String: String] {
        guard !path.isEmpty, let text = try? String(contentsOfFile: path, encoding: .utf8),
              text.hasPrefix("---") else { return [:] }
        var result: [String: String] = [:]
        for line in text.split(separator: "\n").dropFirst() {
            if line.hasPrefix("---") { break }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            result[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return result
    }
}

@MainActor
final class ScheduledTasksStore: ObservableObject {
    static let shared = ScheduledTasksStore()
    @Published var tasks: [ScheduledTaskRecord] = []

    func open(_ run: ScheduledRunRecord) {
        guard let url = URL(string: "claude://code/continue?session=\(run.localID)") else { return }
        NSWorkspace.shared.open(url)
    }

    enum Action: CaseIterable { case runNow, pause, resume, reschedule, delete, create, edit }

    /// The Claude app has no link to its Scheduled page and WinDock doesn't edit the app's schedule file, so a
    /// change goes through Claude itself: a new session in the task's folder with the request typed in its box,
    /// for the user to send. Claude's scheduled-tasks tools then make the change.
    func ask(_ action: Action, _ task: ScheduledTaskRecord) {
        let request: String
        switch action {
        case .runNow: request = "Run my scheduled task `\(task.id)` now."
        case .pause: request = "Pause my scheduled task `\(task.id)`."
        case .resume: request = "Turn my scheduled task `\(task.id)` back on."
        case .reschedule: request = "Change the schedule of my scheduled task `\(task.id)` (now: \(task.scheduleText)) to "
        case .delete: request = "Delete my scheduled task `\(task.id)`."
        case .create: request = "Schedule a task: "
        case .edit: request = "Change the instructions of my scheduled task `\(task.id)`: "
        }
        var components = URLComponents(string: "claude://code/new")!
        components.queryItems = [URLQueryItem(name: "q", value: request)]
            + (task.cwd.isEmpty ? [] : [URLQueryItem(name: "folder", value: task.cwd)])
        if let url = components.url { NSWorkspace.shared.open(url) }
    }

    static func label(_ action: Action) -> String {
        switch action {
        case .runNow: return "Run now"
        case .pause: return "Pause"
        case .resume: return "Resume"
        case .reschedule: return "Change schedule…"
        case .delete: return "Delete…"
        case .create: return "New scheduled task…"
        case .edit: return "Edit instructions…"
        }
    }

    /// Stands in for "no task" when asking Claude to create one.
    static let blank = ScheduledTaskRecord(id: "", name: "", description: "", cron: nil, fireAt: nil, enabled: false,
                                           lastRunAt: nil, cwd: "", promptPath: "", permissionMode: "")

    func editPrompt(_ task: ScheduledTaskRecord) {
        guard !task.promptPath.isEmpty else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: task.promptPath))
    }
}

/// A five-field cron expression (minute hour day-of-month month day-of-week), local time, as Claude uses.
struct CronSchedule {
    let minutes: Set<Int>, hours: Set<Int>, days: Set<Int>, months: Set<Int>, weekdays: Set<Int>
    let anyDay: Bool, anyWeekday: Bool
    private let fields: [String]

    init?(_ expression: String) {
        let fields = expression.split(separator: " ").map(String.init)
        guard fields.count == 5,
              let minutes = Self.parse(fields[0], 0...59), let hours = Self.parse(fields[1], 0...23),
              let days = Self.parse(fields[2], 1...31), let months = Self.parse(fields[3], 1...12),
              let weekdays = Self.parse(fields[4], 0...7) else { return nil }
        self.fields = fields
        self.minutes = minutes; self.hours = hours; self.days = days; self.months = months
        self.weekdays = Set(weekdays.map { $0 % 7 })
        anyDay = fields[2] == "*"; anyWeekday = fields[4] == "*"
    }

    private static func parse(_ field: String, _ range: ClosedRange<Int>) -> Set<Int>? {
        var values = Set<Int>()
        for part in field.split(separator: ",") {
            let pieces = part.split(separator: "/")
            let step = pieces.count == 2 ? Int(pieces[1]) ?? 0 : 1
            guard step > 0 else { return nil }
            var bounds = range
            if pieces[0] != "*" {
                let ends = pieces[0].split(separator: "-").compactMap { Int($0) }
                guard let low = ends.first, range.contains(low) else { return nil }
                let high = ends.count == 2 ? ends[1] : (pieces.count == 2 ? range.upperBound : low)
                guard range.contains(high), high >= low else { return nil }
                bounds = low...high
            }
            values.formUnion(stride(from: bounds.lowerBound, through: bounds.upperBound, by: step))
        }
        return values.isEmpty ? nil : values
    }

    func next(after date: Date) -> Date? {
        let calendar = Calendar.current
        guard var day = calendar.dateInterval(of: .day, for: date)?.start else { return nil }
        for _ in 0..<400 {
            let parts = calendar.dateComponents([.day, .month, .weekday], from: day)
            let dayMatch = days.contains(parts.day ?? 0), weekdayMatch = weekdays.contains((parts.weekday ?? 1) - 1)
            let matches = anyDay && anyWeekday ? true
                : anyDay ? weekdayMatch : anyWeekday ? dayMatch : (dayMatch || weekdayMatch)
            if months.contains(parts.month ?? 0) && matches {
                for hour in hours.sorted() {
                    for minute in minutes.sorted() {
                        if let time = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day), time > date {
                            return time
                        }
                    }
                }
            }
            guard let following = calendar.date(byAdding: .day, value: 1, to: day) else { return nil }
            day = following
        }
        return nil
    }

    var description: String {
        let single = { (s: Set<Int>) in s.count == 1 ? s.first : nil }
        if fields[0].hasPrefix("*/"), fields[1] == "*", anyDay, anyWeekday, fields[3] == "*" {
            return "Every \(fields[0].dropFirst(2)) min"
        }
        if let minute = single(minutes), fields[1] == "*", anyDay, anyWeekday {
            return String(format: "Hourly at :%02d", minute)
        }
        guard let minute = single(minutes), let hour = single(hours), fields[3] == "*",
              let time = Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: Date())
        else { return "cron \(fields.joined(separator: " "))" }
        let at = time.formatted(date: .omitted, time: .shortened)
        if anyDay && anyWeekday { return "Every day at \(at)" }
        if anyDay {
            if weekdays == [1, 2, 3, 4, 5] { return "Weekdays at \(at)" }
            let names = Calendar.current.shortWeekdaySymbols
            return weekdays.sorted().map { names[$0] }.joined(separator: ", ") + " at \(at)"
        }
        if anyWeekday, let day = single(days) { return "Monthly on day \(day) at \(at)" }
        return "cron \(fields.joined(separator: " "))"
    }
}

// MARK: - Taskbar button

/// Scheduled tasks next to the session chips: a calendar button that lists Claude's scheduled tasks and their
/// runs. Its badge counts runs that are working or waiting for you.
struct ScheduledButton: View {
    @ObservedObject private var store = ScheduledTasksStore.shared
    @ObservedObject private var service = AgentStatusService.shared
    @AppStorage("dockSize") private var dockSize: DockSize = .medium
    @State private var showList = false

    private var activeRuns: [(ScheduledRunRecord, AgentState)] {
        store.tasks.flatMap(\.runs).compactMap { run in
            guard let state = service.scheduledRunState(cli: run.cliSessionID),
                  state == .working || state == .needsYou else { return nil }
            return (run, state)
        }
    }

    var body: some View {
        let active = activeRuns
        let waiting = active.contains { $0.1 == .needsYou }
        Button { showList.toggle() } label: {
            ClaudeIconView(name: "CalendarClock", fallback: "calendar.badge.clock", size: 15)
                .foregroundStyle(.secondary)
                .frame(width: 30, height: dockSize.isCompact ? 24 : 28)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(showList ? 0.14 : 0.06)))
                .overlay(alignment: .bottomTrailing) {
                    if waiting {
                        Circle().fill(Color.orange).frame(width: 8, height: 8)
                            .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                            .offset(x: 2, y: 2)
                    } else if !active.isEmpty {
                        SpinnerBadge().background(Circle().fill(Color(nsColor: .windowBackgroundColor)).padding(-1.5))
                            .offset(x: 2, y: 2)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(store.tasks.isEmpty ? "Scheduled tasks" : "Scheduled tasks (\(store.tasks.count))")
        .accessibilityLabel("Scheduled tasks")
        .popover(isPresented: $showList, arrowEdge: .top) {
            ScheduledListView(onOpen: { showList = false })
        }
    }
}

struct ScheduledListView: View {
    var onOpen: () -> Void
    @ObservedObject private var store = ScheduledTasksStore.shared
    @ObservedObject private var service = AgentStatusService.shared
    @State private var details: Set<String> = []
    @State private var allRuns: Set<String> = []
    @State private var fullInstructions: Set<String> = []
    @State private var contentHeight: CGFloat = 200

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Scheduled").font(.system(size: 14, weight: .semibold))
                Spacer()
                iconButton("plus", "New scheduled task (asks Claude)") {
                    store.ask(.create, ScheduledTasksStore.blank); onOpen()
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            Divider()
            if store.tasks.isEmpty {
                Text("No scheduled tasks yet.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .padding(16)
            } else {
                // A popover sizes a ScrollView to almost nothing: give it the list's own height, up to a cap.
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(store.tasks) { task in taskCard(task) }
                    }
                    .padding(12)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                }
                .frame(height: min(max(contentHeight, 80), 560))
            }
        }
        .frame(width: 380)
    }

    private func taskCard(_ task: ScheduledTaskRecord) -> some View {
        let open = details.contains(task.id)
        return VStack(alignment: .leading, spacing: 7) {
            Button { toggle(&details, task.id) } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary).frame(width: 10)
                    Text(task.name).font(.system(size: 13, weight: .semibold)).lineLimit(open ? 4 : 2)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 4)
                    if task.permissionMode == "bypassPermissions" {
                        Image(systemName: "exclamationmark.shield")
                            .font(.system(size: 11)).foregroundStyle(.orange)
                            .help("Skips all approvals when it runs")
                    }
                    pill(task.status.text, task.status.color)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(open ? "Hide details" : "Show details: folder, approvals, instructions, history")

            VStack(alignment: .leading, spacing: 2) {
                Label(task.scheduleText, systemImage: task.isOneTime ? "calendar" : "repeat")
                if let next = task.nextRun {
                    Label("Next \(ScheduledTaskRecord.dayTime(next))", systemImage: "arrow.forward.circle")
                } else if let last = task.lastRunAt, !task.isOneTime {
                    Label("Last ran \(ScheduledTaskRecord.dayTime(last))", systemImage: "clock.arrow.circlepath")
                }
            }
            .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
            .labelStyle(CompactLabelStyle())

            if !task.description.isEmpty {
                Text(task.description).font(.system(size: 12)).foregroundStyle(.secondary)
                    .lineLimit(open ? nil : 2).fixedSize(horizontal: false, vertical: open)
            }
            if open { detailsBlock(task) }

            if !task.runs.isEmpty {
                let shown = allRuns.contains(task.id) ? task.runs : Array(task.runs.prefix(open ? 5 : 2))
                VStack(alignment: .leading, spacing: 3) {
                    if open { sectionTitle("History") }
                    ForEach(shown) { run in runRow(run) }
                    if task.runs.count > shown.count || allRuns.contains(task.id) && task.runs.count > 2 {
                        Button(allRuns.contains(task.id) ? "Fewer runs" : "All \(task.runs.count) runs") {
                            toggle(&allRuns, task.id)
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary)
                        .padding(.leading, 6).padding(.top, 1)
                        .help(allRuns.contains(task.id) ? "Show only the latest runs" : "Show every run of this task")
                    }
                }
            }
            actionsRow(task)
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.primary.opacity(0.05)))
    }

    @ViewBuilder
    private func detailsBlock(_ task: ScheduledTaskRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !task.cwd.isEmpty {
                detailRow("Folder") {
                    Button(task.cwd.replacingOccurrences(of: NSHomeDirectory(), with: "~")) {
                        NSWorkspace.shared.open(URL(fileURLWithPath: task.cwd)); onOpen()
                    }
                    .buttonStyle(.link)
                    .help("Show this folder in Finder")
                }
            }
            detailRow("Approvals") {
                Text(task.approvalsText)
                    .foregroundStyle(task.permissionMode == "bypassPermissions" ? Color.orange : Color.primary)
            }
            let instructions = task.instructions
            if !instructions.isEmpty {
                let full = fullInstructions.contains(task.id)
                VStack(alignment: .leading, spacing: 4) {
                    sectionTitle("Instructions")
                    Text(instructions)
                        .font(.system(size: 11.5, design: .monospaced))
                        .lineLimit(full ? nil : 6)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
                    Button(full ? "Show less" : "Show all") { toggle(&fullInstructions, task.id) }
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary)
                        .help(full ? "Collapse the instructions" : "Show the whole prompt")
                }
            }
        }
        .font(.system(size: 12))
        .padding(.top, 2)
    }

    private func detailRow<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).foregroundStyle(.secondary).frame(width: 72, alignment: .leading)
            content().lineLimit(1).truncationMode(.middle)
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
    }

    private func actionsRow(_ task: ScheduledTaskRecord) -> some View {
        HStack(spacing: 2) {
            if task.isOneTime && !task.enabled {
                iconButton("play.fill", "Run again (asks Claude)") { store.ask(.runNow, task); onOpen() }
            } else {
                iconButton("play.fill", "Run now (asks Claude)") { store.ask(.runNow, task); onOpen() }
                if task.enabled {
                    iconButton("pause.fill", "Pause (asks Claude)") { store.ask(.pause, task); onOpen() }
                } else {
                    iconButton("arrow.clockwise", "Resume (asks Claude)") { store.ask(.resume, task); onOpen() }
                }
            }
            iconButton("clock.arrow.circlepath", "Change schedule (asks Claude)") { store.ask(.reschedule, task); onOpen() }
            iconButton("pencil", "Edit instructions (asks Claude) · ⌥-click opens the SKILL.md file") {
                let option = (NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags).contains(.option)
                if option && !task.promptPath.isEmpty { store.editPrompt(task) } else { store.ask(.edit, task) }
                onOpen()
            }
            Spacer()
            iconButton("trash", "Delete (asks Claude)", role: .destructive) { store.ask(.delete, task); onOpen() }
        }
        .padding(.top, 2)
    }

    private func toggle(_ set: inout Set<String>, _ id: String) {
        if set.contains(id) { set.remove(id) } else { set.insert(id) }
    }

    private func iconButton(_ symbol: String, _ label: String, role: ButtonRole? = nil,
                            action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 30, height: 26)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(role == .destructive ? Color.red.opacity(0.85) : Color.secondary)
        .help(label)
        .accessibilityLabel(label)
    }

    private func pill(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.14)))
    }

    private func runRow(_ run: ScheduledRunRecord) -> some View {
        let state = service.scheduledRunState(cli: run.cliSessionID)
        let style = run.outcomeStyle
        let label: String = state == .working ? "Running" : state == .needsYou ? "Waiting for you" : style.label
        return Button { store.open(run); onOpen() } label: {
            HStack(spacing: 8) {
                Group {
                    switch state {
                    case .working: SpinnerBadge(size: 11)
                    case .needsYou: Circle().fill(Color.orange).frame(width: 9, height: 9)
                    default: Image(systemName: style.symbol).font(.system(size: 12)).foregroundStyle(style.color)
                    }
                }
                .frame(width: 14)
                VStack(alignment: .leading, spacing: 1) {
                    Text(ScheduledTaskRecord.dayTime(run.createdAt)).font(.system(size: 12, weight: .medium))
                    let line = run.needsAction.isEmpty ? run.summary : run.needsAction
                    if !line.isEmpty {
                        Text(line).font(.system(size: 11.5)).foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                if run.archived {
                    Image(systemName: "archivebox").font(.system(size: 10)).foregroundStyle(.tertiary)
                }
                Image(systemName: "arrow.up.forward.app").font(.system(size: 11)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 7).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(label)\(run.archived ? " · archived" : "") · open this run in Claude")
    }
}

/// Icon and text close together, icon dimmed: for the small schedule lines.
struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.font(.system(size: 10.5)).frame(width: 13)
            configuration.title
        }
    }
}
