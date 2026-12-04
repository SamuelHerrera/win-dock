import AppKit

/// An app found in one of the Applications folders, for the Start menu.
struct InstalledApp: Identifiable, Hashable {
    let id: String          // bundle identifier (or path when there is none)
    let name: String
    let url: URL
    /// Small, already-decoded icon, so drawing the grid never reads icon files on the main thread.
    let icon: NSImage
    /// Set for a TwinDesk launcher (`~/Applications/MacShare Apps`): an app on the phone or on another
    /// computer that TwinDesk opens in a Mac window.
    var remote: RemoteKind? = nil

    enum RemoteKind { case phone, computer }

    static func == (a: InstalledApp, b: InstalledApp) -> Bool { a.id == b.id && a.url == b.url }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// Lists the apps installed on this Mac (the same folders Launchpad/Apps reads), sorted by name.
/// The scan (and icon decoding) runs off the main thread: once at launch, so the first open is instant,
/// then again each time the Start menu opens to pick up installs and removals.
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
                if found != self.apps { self.apps = found }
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
                var remote: InstalledApp.RemoteKind?
                if let twinDeskId = bundle?.infoDictionary?["MacSharePcAppId"] as? String {
                    remote = twinDeskId.hasPrefix("phone:") ? .phone : .computer
                }
                result.append(InstalledApp(id: id, name: name, url: url, icon: renderedIcon(url, rounded: remote != nil), remote: remote))
            }
        }
        // Finder lives outside the Applications folders.
        let finder = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
        if !seen.contains("com.apple.finder"), fm.fileExists(atPath: finder.path) {
            result.append(InstalledApp(id: "com.apple.finder", name: "Finder", url: finder, icon: renderedIcon(finder)))
        }
        // By name; a Mac app comes before a remote app of the same name.
        return result.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? ($0.remote == nil && $1.remote != nil) : order == .orderedAscending
        }
    }

    /// Draws the app icon once into an 80×80 px bitmap (40 pt at 2×). NSWorkspace icons are lazy,
    /// multi-resolution images; decoding them here keeps that work off the main thread.
    nonisolated private static func renderedIcon(_ url: URL, rounded: Bool = false) -> NSImage {
        // TwinDesk launchers keep the phone app's icon as Resources/icon.png and don't always declare it.
        let png = url.appendingPathComponent("Contents/Resources/icon.png")
        let source = (rounded ? NSImage(contentsOf: png) : nil) ?? NSWorkspace.shared.icon(forFile: url.path)
        let px = 80
        guard let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return source }
        let gctx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = gctx
        var rect = NSRect(x: 0, y: 0, width: px, height: px)
        if rounded {
            // Same footprint and corner shape as a macOS app icon.
            rect = rect.insetBy(dx: 8, dy: 8)
            NSBezierPath(roundedRect: rect, xRadius: 14, yRadius: 14).addClip()
        }
        source.draw(in: rect)
        NSGraphicsContext.restoreGraphicsState()
        guard let cg = ctx.makeImage() else { return source }
        return NSImage(cgImage: cg, size: NSSize(width: 40, height: 40))
    }
}
