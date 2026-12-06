import Foundation

/// What the user is writing in each session panel's reply box, and the files attached to it. Kept outside the
/// panel, so closing a panel (or WinDock) and opening it again brings the draft back. Saved to reply-drafts.json.
@MainActor
final class ReplyDrafts: ObservableObject {
    static let shared = ReplyDrafts()

    struct Entry: Codable, Equatable {
        var text = ""
        var files: [String] = []
        var isEmpty: Bool { text.isEmpty && files.isEmpty }
    }

    @Published private(set) var entries: [String: Entry] = [:]
    private var saveTask: Task<Void, Never>?
    private var fileURL: URL { ClaudeCLI.supportDir.appendingPathComponent("reply-drafts.json") }

    private init() {
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) {
            entries = decoded.mapValues { entry in
                var entry = entry
                entry.files = entry.files.filter { FileManager.default.fileExists(atPath: $0) }
                return entry
            }.filter { !$0.value.isEmpty }
        }
    }

    func text(_ id: String) -> String { entries[id]?.text ?? "" }

    func files(_ id: String) -> [URL] { (entries[id]?.files ?? []).map { URL(fileURLWithPath: $0) } }

    func setText(_ text: String, for id: String) {
        update(id) { $0.text = text }
    }

    func attach(_ urls: [URL], to id: String) {
        update(id) { entry in
            for url in urls where !entry.files.contains(url.path) { entry.files.append(url.path) }
        }
    }

    func remove(_ url: URL, from id: String) {
        update(id) { $0.files.removeAll { $0 == url.path } }
    }

    func clear(_ id: String) {
        update(id) { $0 = Entry() }
    }

    private func update(_ id: String, _ change: (inout Entry) -> Void) {
        var entry = entries[id] ?? Entry()
        change(&entry)
        guard entry != (entries[id] ?? Entry()) else { return }
        entries[id] = entry.isEmpty ? nil : entry
        scheduleSave()
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self else { return }
            if let data = try? JSONEncoder().encode(self.entries) {
                try? data.write(to: self.fileURL, options: .atomic)
            }
        }
    }
}
