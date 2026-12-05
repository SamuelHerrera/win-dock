import Foundation
import SwiftUI

/// A command, monitor or agent a Claude Code session left running in the background.
struct BackgroundTask: Equatable, Identifiable {
    let id: String          // the tool call's id
    let title: String
    let kind: String        // Bash, Monitor, Agent…
    let startedAt: Date
}

/// Reads the background tasks still running in Claude Code sessions from their transcripts: a tool call with
/// run_in_background (or a Monitor) starts one, and a <task-notification> naming its tool call ends it. Only
/// the transcripts of sessions on the taskbar are watched, each with a file watcher (no polling).
@MainActor
final class BackgroundTaskTracker: ObservableObject {
    static let shared = BackgroundTaskTracker()

    /// Running tasks, by transcript path.
    @Published private(set) var running: [String: [BackgroundTask]] = [:]

    private var watchers: [String: DispatchSourceFileSystemObject] = [:]
    private var pending: [String: DispatchWorkItem] = [:]
    private let queue = DispatchQueue(label: "windock.background-tasks")

    func tasks(for session: AgentSession) -> [BackgroundTask] {
        session.transcriptPath.isEmpty ? [] : running[session.transcriptPath] ?? []
    }

    /// Watches exactly these transcripts (the taskbar's sessions); stops watching the rest.
    func watch(_ paths: Set<String>) {
        for (path, source) in watchers where !paths.contains(path) {
            source.cancel()
            watchers[path] = nil
            running[path] = nil
        }
        for path in paths where watchers[path] == nil && !path.isEmpty {
            let fd = open(path, O_EVTONLY)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename],
                                                                   queue: queue)
            source.setEventHandler { [weak self] in
                Task { @MainActor in self?.schedule(path) }
            }
            source.setCancelHandler { close(fd) }
            source.resume()
            watchers[path] = source
            schedule(path, delay: 0)
        }
    }

    private func schedule(_ path: String, delay: Double = 1.0) {
        pending[path]?.cancel()
        let work = DispatchWorkItem {
            let tasks = Self.read(path)
            Task { @MainActor in
                guard BackgroundTaskTracker.shared.watchers[path] != nil else { return }
                if BackgroundTaskTracker.shared.running[path] != tasks { BackgroundTaskTracker.shared.running[path] = tasks }
            }
        }
        pending[path] = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// The tasks started in the transcript's last 4 MB that no notification has ended. A task older than a day
    /// is treated as gone (its session most likely stopped without saying so).
    nonisolated static func read(_ path: String) -> [BackgroundTask] {
        guard let handle = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 4_194_304 ? size - 4_194_304 : 0)
        let data = handle.readDataToEndOfFile()
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var started: [String: BackgroundTask] = [:]
        var order: [String] = []
        var ended = Set<String>()
        let startMarkers = [Data("run_in_background".utf8), Data("\"name\":\"Monitor\"".utf8)]
        let endMarker = Data("task-notification".utf8)
        let errorMarker = Data("\"is_error\":true".utf8)
        for line in data.split(separator: 0x0A) {
            let starts = startMarkers.contains { line.range(of: $0) != nil }
            let ends = line.range(of: endMarker) != nil
            let failed = line.range(of: errorMarker) != nil
            guard starts || ends || failed,
                  let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let message = object["message"] as? [String: Any] else { continue }
            let when = (object["timestamp"] as? String).flatMap { iso.date(from: $0) } ?? Date()
            let blocks = message["content"] as? [[String: Any]] ?? []
            if object["type"] as? String == "assistant" {
                for block in blocks where block["type"] as? String == "tool_use" {
                    guard let id = block["id"] as? String, let name = block["name"] as? String else { continue }
                    let input = block["input"] as? [String: Any] ?? [:]
                    let background = name == "Monitor" || input["run_in_background"] as? Bool == true
                        || (input["run_in_background"] as? String)?.lowercased() == "true"
                    guard background else { continue }
                    let text = (input["description"] as? String) ?? (input["command"] as? String) ?? name
                    let title = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? name
                    started[id] = BackgroundTask(id: id, title: title, kind: name, startedAt: when)
                    order.append(id)
                }
            } else {
                // A notification (in a string or text block) names the finished task's tool call.
                var texts = blocks.compactMap { $0["text"] as? String }
                if let text = message["content"] as? String { texts.append(text) }
                for text in texts where text.contains("<task-notification>") {
                    for id in ids(in: text, tag: "tool-use-id") { ended.insert(id) }
                }
                // A background call that failed to start never ran.
                for block in blocks where block["type"] as? String == "tool_result" && block["is_error"] as? Bool == true {
                    if let id = block["tool_use_id"] as? String { ended.insert(id) }
                }
            }
        }
        let cutoff = Date().addingTimeInterval(-86_400)
        return order.compactMap { started[$0] }
            .filter { !ended.contains($0.id) && $0.startedAt > cutoff }
            .sorted { $0.startedAt < $1.startedAt }
    }

    nonisolated private static func ids(in text: String, tag: String) -> [String] {
        var result: [String] = []
        var rest = text[...]
        while let open = rest.range(of: "<\(tag)>"), let close = rest.range(of: "</\(tag)>", range: open.upperBound..<rest.endIndex) {
            result.append(String(rest[open.upperBound..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines))
            rest = rest[close.upperBound...]
        }
        return result
    }
}

/// The small badge a chip's icon wears while its session has background tasks running: a quiet grey gear (with
/// the count when there are several) on the same dark plate as the status badges, top-right of the icon.
struct BackgroundBadge: View {
    let count: Int

    var body: some View {
        HStack(spacing: 1) {
            Image(systemName: "gearshape.fill").font(.system(size: 7, weight: .semibold))
            if count > 1 { Text("\(count)").font(.system(size: 7.5, weight: .semibold)) }
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, count > 1 ? 2.5 : 0)
        .frame(minWidth: 10, minHeight: 10)
        .background(Capsule().fill(Color(nsColor: .windowBackgroundColor)).padding(-1))
        .accessibilityLabel("\(count) background task\(count == 1 ? "" : "s") running")
    }
}

func backgroundTasksHelp(_ tasks: [BackgroundTask], now: Date) -> String {
    tasks.map { "\($0.kind == "Bash" ? "" : "\($0.kind): ")\($0.title) (\(agentElapsed($0.startedAt, now: now)))" }
        .joined(separator: "\n")
}
