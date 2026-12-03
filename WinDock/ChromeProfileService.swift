import AppKit
import ApplicationServices

/// A Chrome profile as listed in Chrome's "Local State" file.
struct ChromeProfile: Hashable {
    let directory: String      // e.g. "Default", "Profile 1"
    let name: String           // e.g. "CM"
    let image: NSImage?        // Google account picture, if Chrome saved one

    var initial: String { String(name.prefix(1)).uppercased() }

    static func == (lhs: ChromeProfile, rhs: ChromeProfile) -> Bool { lhs.directory == rhs.directory }
    func hash(into hasher: inout Hasher) { hasher.combine(directory) }
}

/// Splits Google Chrome into one taskbar item per open profile.
///
/// Each Chrome window shows its profile in a toolbar button (the avatar / identity pill)
/// whose accessibility description is the profile's name (or "Work" for a managed profile).
/// That label is matched against the profiles in Chrome's "Local State" file. A window's
/// profile never changes, so results are cached by window id.
final class ChromeProfileService: @unchecked Sendable {
    static let shared = ChromeProfileService()
    static let chromeBundleID = "com.google.Chrome"

    private let lock = NSLock()
    private var windowProfiles: [CGWindowID: String] = [:]   // window id -> profile directory
    private var profiles: [ChromeProfile] = []
    private var labels: [String: String] = [:]                 // button label -> profile directory
    private var localStateDate: Date?

    private var localStateURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Google/Chrome/Local State")
    }

    // MARK: - Public

    /// Returns one DockApp per Chrome profile with open windows, or `[app]` unchanged when
    /// only one profile (or none that can be identified) has windows.
    func split(_ app: DockApp) -> [DockApp] {
        guard app.bundleIdentifier == Self.chromeBundleID, app.windows.count > 1 else { return [app] }
        reloadProfilesIfNeeded()

        var groups: [String: [WindowInfo]] = [:]
        var order: [String] = []
        var unknown: [WindowInfo] = []
        for window in app.windows {
            let pid = app.process(owningWindow: window.windowID)?.processIdentifier
            if let pid, let dir = profileDirectory(for: window.windowID, pid: pid) {
                if groups[dir] == nil { order.append(dir) }
                groups[dir, default: []].append(window)
            } else {
                unknown.append(window)
            }
        }
        guard groups.count > 1 else { return [app] }

        let known = lock.withLock { profiles }
        order.sort()
        return order.enumerated().map { index, dir in
            var item = app
            item.windows = (groups[dir] ?? []) + (index == 0 ? unknown : [])
            item.profile = known.first { $0.directory == dir }
                ?? ChromeProfile(directory: dir, name: dir, image: nil)
            return item
        }
    }

    /// Opens a new window in the given profile.
    func openNewWindow(appURL: URL?, profile: ChromeProfile) {
        let url = appURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.chromeBundleID)
        guard let url else { return }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        task.arguments = ["-n", "-a", url.path, "--args", "--profile-directory=\(profile.directory)"]
        do { try task.run() } catch {
            AppLogger.shared.error("Failed to open Chrome profile \(profile.directory): \(error)")
        }
    }

    // MARK: - Profiles from Local State

    private func reloadProfilesIfNeeded() {
        let modified = (try? FileManager.default.attributesOfItem(atPath: localStateURL.path))?[.modificationDate] as? Date
        if lock.withLock({ localStateDate != nil && localStateDate == modified }) { return }

        guard let data = try? Data(contentsOf: localStateURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cache = (json["profile"] as? [String: Any])?["info_cache"] as? [String: [String: Any]] else {
            return
        }

        let base = localStateURL.deletingLastPathComponent()
        var newProfiles: [ChromeProfile] = []
        var newLabels: [String: String] = [:]
        let managedCount = cache.values.filter { ($0["is_managed"] as? Int ?? 0) != 0 }.count

        for (dir, info) in cache {
            let name = info["name"] as? String ?? dir
            var image: NSImage?
            if let file = info["gaia_picture_file_name"] as? String, !file.isEmpty {
                image = NSImage(contentsOf: base.appendingPathComponent(dir).appendingPathComponent(file))
            }
            newProfiles.append(ChromeProfile(directory: dir, name: name, image: image))

            for key in ["name", "gaia_given_name", "gaia_name", "user_name", "enterprise_label"] {
                if let label = info[key] as? String, !label.isEmpty { newLabels[label] = dir }
            }
            // A managed profile's identity pill reads "Work" unless it has its own label.
            if (info["is_managed"] as? Int ?? 0) != 0, managedCount == 1,
               (info["enterprise_label"] as? String ?? "").isEmpty {
                newLabels["Work"] = dir
            }
        }

        lock.withLock {
            profiles = newProfiles
            labels = newLabels
            localStateDate = modified
        }
        AppLogger.shared.info("ChromeProfileService: loaded \(newProfiles.count) Chrome profiles")
    }

    // MARK: - Window -> profile

    private func profileDirectory(for windowID: CGWindowID, pid: pid_t) -> String? {
        if let cached = lock.withLock({ windowProfiles[windowID] }) { return cached }

        let axApp = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return nil }

        let currentLabels = lock.withLock { labels }
        for window in windows {
            var wid: CGWindowID = 0
            guard _AXUIElementGetWindow(window, &wid) == .success, wid == windowID else { continue }
            guard let label = findProfileLabel(in: window, labels: currentLabels),
                  let dir = currentLabels[label] else { return nil }
            lock.withLock { windowProfiles[windowID] = dir }
            return dir
        }
        return nil
    }

    /// Breadth-first search for the first button whose label is a known profile label.
    /// The toolbar comes before the bookmarks bar and page content, and web content is skipped.
    private func findProfileLabel(in window: AXUIElement, labels: [String: String]) -> String? {
        var queue: [AXUIElement] = [window]
        var visited = 0
        while !queue.isEmpty, visited < 1500 {
            let element = queue.removeFirst()
            visited += 1
            let role = stringAttribute(element, kAXRoleAttribute) ?? ""
            if role == "AXWebArea" { continue }
            if role == kAXButtonRole as String {
                for attribute in [kAXDescriptionAttribute, kAXTitleAttribute] {
                    if let label = stringAttribute(element, attribute), labels[label] != nil { return label }
                }
            }
            var children: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children) == .success,
               let list = children as? [AXUIElement] {
                queue.append(contentsOf: list)
            }
        }
        return nil
    }

    private func stringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }
}
