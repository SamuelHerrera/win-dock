import AppKit

/// Windows-style focus: when the active app's last visible window is minimized or closed,
/// macOS leaves that app active with nothing on screen. This hands focus to the next
/// visible window instead. Only fires when the app had a visible window when the user
/// pressed the mouse or a ⌘ shortcut, so opening an empty app's menus never steals focus.
@MainActor
final class FocusHandoff {
    static let shared = FocusHandoff()
    static let settingKey = "focusNextWindowWhenLastCloses"

    private var armedPID: pid_t?
    private var checks: [DispatchWorkItem] = []
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    private var isEnabled: Bool {
        UserDefaults.standard.object(forKey: Self.settingKey) as? Bool ?? true
    }

    /// Mouse-down / ⌘-key-down in another app: remember whether its front app has a visible window.
    func noteInputBegan() {
        guard isEnabled, let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ownPID else { armedPID = nil; return }
        armedPID = Self.visibleWindows().contains { $0.pid == front.processIdentifier } ? front.processIdentifier : nil
    }

    /// Mouse-up / ⌘-key-up: check after the close and after the minimize animation.
    func noteInputEnded() {
        guard isEnabled, let pid = armedPID else { return }
        checks.forEach { $0.cancel() }
        checks = [0.35, 0.9].map { delay in
            let work = DispatchWorkItem { [weak self] in self?.handOffIfEmpty(pid: pid) }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            return work
        }
    }

    private func handOffIfEmpty(pid: pid_t) {
        guard armedPID == pid,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
        let windows = Self.visibleWindows()
        guard !windows.contains(where: { $0.pid == pid }) else { return }
        armedPID = nil
        guard let next = windows.first(where: { $0.pid != pid && $0.pid != ownPID }) else { return }
        AppLogger.shared.info("Focus handoff: front app \(pid) has no visible windows, focusing \(next.pid)")
        focusWindowWithPrivateAPIs(windowID: next.id, pid: next.pid)
    }

    /// On-screen normal windows of regular apps, front to back.
    private static func visibleWindows() -> [(id: CGWindowID, pid: pid_t)] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        var regular: [pid_t: Bool] = [:]
        return list.compactMap { info in
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let number = info[kCGWindowNumber as String] as? Int,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let b = info[kCGWindowBounds as String] as? [String: CGFloat],
                  (b["Width"] ?? 0) > 80, (b["Height"] ?? 0) > 80 else { return nil }
            let isRegular = regular[pid] ?? {
                let r = NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular
                regular[pid] = r
                return r
            }()
            return isRegular ? (CGWindowID(number), pid) : nil
        }
    }
}
