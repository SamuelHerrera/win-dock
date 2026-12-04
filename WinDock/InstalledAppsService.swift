import AppKit

/// An app found in one of the Applications folders, for the Start menu.
struct InstalledApp: Identifiable, Hashable {
    let id: String          // bundle identifier (or path when there is none)
    let name: String
    let url: URL
}

/// Lists the apps installed on this Mac (the same folders Launchpad/Apps reads), sorted by name.
/// The scan runs off the main thread and is refreshed each time the Start menu opens.
@MainActor
final class InstalledAppsService: ObservableObject {
    static let shared = InstalledAppsService()

    @Published private(set) var apps: [InstalledApp] = []
    private var isScanning = false

    private init() {}

    func refresh() {
        guard !isScanning else { return }
        isScanning = true
        Task.detached(priority: .userInitiated) {
            let found = Self.scan()
            await MainActor.run {
                self.apps = found
                self.isScanning = false
            }
        }
    }

    /// Opens the app; failures are logged.
    func launch(_ app: InstalledApp) {
        NSWorkspace.shared.openApplication(at: app.url, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if let error {
                AppLogger.shared.error("Start menu could not open \(app.name): \(error.localizedDescription)")
            }
        }
    }

    nonisolated private static func scan() -> [InstalledApp] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let roots = [
            URL(fileURLWithPath: "/Applications"),
            URL(fileURLWithPath: "/System/Applications"),
            home.appendingPathComponent("Applications"),
        ]
        var seen = Set<String>()
        var result: [InstalledApp] = []

        for root in roots {
            guard let walker = fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { continue }
            for case let url as URL in walker {
                // Apps sit at the top level or one folder down (Utilities, "Chrome Apps", vendor folders).
                if walker.level > 2 { walker.skipDescendants(); continue }
                // TwinDesk's launchers for phone apps duplicate real apps; they live in their own folder.
                if url.lastPathComponent == "MacShare Apps" { walker.skipDescendants(); continue }
                guard url.pathExtension == "app" else { continue }
                let bundle = Bundle(url: url)
                let id = bundle?.bundleIdentifier ?? url.path
                guard !seen.contains(id), id != Bundle.main.bundleIdentifier else { continue }
                // Skip background-only helpers and agents that have nothing to show.
                if let info = bundle?.infoDictionary,
                   (info["LSUIElement"] as? Bool == true || info["LSUIElement"] as? String == "1"),
                   info["LSBackgroundOnly"] != nil {
                    continue
                }
                seen.insert(id)
                var name = fm.displayName(atPath: url.path)
                if name.hasSuffix(".app") { name = String(name.dropLast(4)) }
                result.append(InstalledApp(id: id, name: name, url: url))
            }
        }
        // Finder lives outside the Applications folders.
        let finder = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
        if !seen.contains("com.apple.finder"), fm.fileExists(atPath: finder.path) {
            result.append(InstalledApp(id: "com.apple.finder", name: "Finder", url: finder))
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
