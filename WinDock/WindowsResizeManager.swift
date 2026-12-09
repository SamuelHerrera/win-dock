import AppKit
import CoreGraphics
import SwiftUI

// This class manages the resizing of windows to prevent overlap with the dock area.
// It observes window events and adjusts positions as necessary.
// It also handles dock area updates based on user settings and screen parameters.
// The manager runs in the background and can be started/stopped based on user preferences.
// It prefers to only move windows that are overlapping the dock area.
// Resizing is a secondary action to ensure the window remains on screen after being moved.
// do it only for the running, active and visible windows
// create relevant logs of start, stop, and adjustments
// This class is a singleton to ensure only one instance manages window resizing across the app.

class WindowsResizeManager: ObservableObject {

    // MARK: - Properties

    static let shared = WindowsResizeManager()

    @Published private(set) var isRunning = false

    private var dockAreas: [NSScreen: CGRect] = [:]
    private var dockPosition: DockPosition = .bottom
    private var monitoringTimer: Timer?
    /// Global mouse-up / key-up monitor: windows are usually maximised or resized by a click
    /// (title-bar double-click, green button, drag) or a shortcut, so check right after one.
    private var eventMonitor: Any?
    private var pendingEventCheck: DispatchWorkItem?
    /// Frames we tried to move a window away from, with the attempt count. After
    /// `maxAdjustmentAttempts` the app is assumed to snap it back, so we stop retrying.
    private var rejectedAdjustments: [CGWindowID: (frame: CGRect, attempts: Int)] = [:]
    /// Last frame seen per window. A window whose size is unchanged since then was only
    /// moved (the user dragged it), so it is left where the user put it, even over the taskbar.
    private var lastSeenFrames: [CGWindowID: CGRect] = [:]
    /// Windows whose size changed and that wait to settle before being fitted, with their frame
    /// before the change.
    private var pendingFits: [CGWindowID: CGRect] = [:]
    /// Windows we shrank to clear the taskbar: the frame we gave them and the frame they had
    /// before the change (e.g. before a maximise), so a second double-click restores it.
    private var fittedWindows: [CGWindowID: (fitted: CGRect, before: CGRect)] = [:]
    /// Set when the taskbar area changes, so every window is re-checked once regardless of history.
    private var forceNextCheck = true
    private static let maxAdjustmentAttempts = 3
    private static let minimumWindowSize = CGSize(width: 100, height: 50)
    
    // References to other managers for state checking
    private let fullscreenManager = FullscreenDetectionManager.shared

    // MARK: - Lifecycle & Running Control

    private init() {
        setupNotifications()
        updateDockAreaFromSettings()
    }

    deinit {
        stop()
        NotificationCenter.default.removeObserver(self)
    }

    func start() {
        guard !isRunning else { return }

        if !checkAccessibilityPermissions() {
            requestAccessibilityPermissions()
            return
        }

        isRunning = true
        updateDockAreaFromSettings()
        startPeriodicMonitoring()
        AppLogger.shared.info("WindowsResizeManager started successfully.")
    }

    func stop() {
        guard isRunning else { return }

        isRunning = false
        monitoringTimer?.invalidate()
        monitoringTimer = nil
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        eventMonitor = nil
        pendingEventCheck?.cancel()
        AppLogger.shared.info("WindowsResizeManager stopped.")
    }

    // MARK: - Notification Handling

    private func setupNotifications() {
        let notificationCenter = NotificationCenter.default
        notificationCenter.addObserver(
            self,
            selector: #selector(dockSettingsChanged),
            name: NSNotification.Name("WinDockPositionChanged"),
            object: nil
        )
        notificationCenter.addObserver(
            self,
            selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        notificationCenter.addObserver(
            self,
            selector: #selector(userDefaultsChanged),
            name: UserDefaults.didChangeNotification,
            object: nil
        )
    }

    @objc private func userDefaultsChanged() {
        DispatchQueue.main.async { [weak self] in
            self?.refreshDockAreasIfChanged()
        }
    }

    /// Screens that show the taskbar: all of them, or only the main (menu bar) screen.
    private static func taskbarScreens() -> [NSScreen] {
        let showOnAll = UserDefaults.standard.object(forKey: "showOnAllSpaces") as? Bool ?? true
        return showOnAll ? NSScreen.screens : Array(NSScreen.screens.prefix(1))
    }

    private func refreshDockAreasIfChanged() {
        let positionRaw = UserDefaults.standard.string(forKey: "dockPosition") ?? "bottom"
        let newAreas = Dictionary(uniqueKeysWithValues: Self.taskbarScreens().map {
            ($0, dockFrame(for: DockPosition(rawValue: positionRaw) ?? .bottom, screen: $0))
        })
        guard newAreas != dockAreas else { return }
        updateDockAreaFromSettings()
    }

    @objc private func dockSettingsChanged() {
        let enableWindowsResize = UserDefaults.standard.bool(forKey: "enableWindowsResize")
        if enableWindowsResize && !isRunning {
            start()
        } else if !enableWindowsResize && isRunning {
            stop()
        }
        
        updateDockAreaFromSettings()
        if isRunning {
            resizeAndMoveWindowsIfNeeded()
        }
    }

    @objc private func screenParametersChanged() {
        updateDockAreaFromSettings()
        if isRunning {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                self.resizeAndMoveWindowsIfNeeded()
            }
        }
    }

    // MARK: - Dock Area Management

    private func updateDockAreaFromSettings() {
        let dockPositionStr = UserDefaults.standard.string(forKey: "dockPosition") ?? "bottom"
        dockPosition = DockPosition(rawValue: dockPositionStr) ?? .bottom

        dockAreas.removeAll()
        rejectedAdjustments.removeAll()
        forceNextCheck = true
        for (index, screen) in Self.taskbarScreens().enumerated() {
            let dockArea = dockFrame(for: dockPosition, screen: screen)
            dockAreas[screen] = dockArea
            AppLogger.shared.info("Screen \(index): \(screen.frame), Dock area: \(dockArea)")
        }
        AppLogger.shared.info("Updated dock areas for position: \(dockPosition.rawValue) across \(NSScreen.screens.count) screens")
    }

    // MARK: - Accessibility Permissions

    private func checkAccessibilityPermissions() -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): false] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    private func requestAccessibilityPermissions() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
        AXIsProcessTrustedWithOptions(options)
    }

    // MARK: - Window Monitoring & Adjustment

    private func startPeriodicMonitoring() {
        monitoringTimer?.invalidate()
        // Settings/screen-change notifications drive prompt adjustments; this is a low-frequency
        // safety sweep. The scan is skipped entirely when resizing is disabled.
        monitoringTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            self?.resizeAndMoveWindowsIfNeeded()
        }

        if eventMonitor == nil {
            eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp, .keyUp]) { [weak self] _ in
                self?.scheduleEventCheck()
            }
        }
    }

    /// Sample a few times after a click or key press: a resized window is fitted once its
    /// frame is the same on two scans, i.e. once the zoom/resize animation has finished.
    private func scheduleEventCheck() {
        pendingEventCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.resizeAndMoveWindowsIfNeeded()
            for delay in [0.2, 0.45, 0.9] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.resizeAndMoveWindowsIfNeeded()
                }
            }
        }
        pendingEventCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }
    
    /// Checks if window resizing should be disabled based on dock hiding or fullscreen state
    private func shouldDisableResizing() -> Bool {
        // Check if WinDock auto-hide is enabled and dock is currently hidden
        let autoHide = UserDefaults.standard.bool(forKey: "autoHide")
        
        // Check if there's a fullscreen window
        let hasFullscreenWindow = fullscreenManager.hasFullscreenWindow
               
        if autoHide {
            AppLogger.shared.debug("Window resizing disabled: WinDock auto-hide is enabled")
            return true
        }
        
        if hasFullscreenWindow {
            AppLogger.shared.debug("Window resizing disabled: Fullscreen window detected")
            return true
        }
        
        return false
    }

    func resizeAndMoveWindowsIfNeeded() {
        guard isRunning, !dockAreas.isEmpty else {
            AppLogger.shared.warning("WindowsResizeManager is not running or dock areas are empty.")
            return
        }
        if shouldDisableResizing() { return }

        guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            AppLogger.shared.error("Failed to retrieve window list.")
            return
        }

        let filteredWindows = windowList.compactMap { windowInfo -> (windowInfo: [String: Any], pid: pid_t, windowFrame: CGRect)? in
            guard
                let pid = windowInfo[kCGWindowOwnerPID as String] as? pid_t,
                let boundsDict = windowInfo[kCGWindowBounds as String] as? [String: CGFloat],
                let windowFrame = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                windowInfo[kCGWindowIsOnscreen as String] as? Bool == true,
                windowInfo[kCGWindowLayer as String] as? Int == 0,
                windowFrame.width > Self.minimumWindowSize.width,
                windowFrame.height > Self.minimumWindowSize.height
            else { return nil }
            return (windowInfo, pid, windowFrame)
        }
        guard !filteredWindows.isEmpty else { return }
        pruneRejectedAdjustments(liveWindowFrames: windowFrames(in: windowList))

        let force = forceNextCheck
        forceNextCheck = false
        let previousFrames = lastSeenFrames
        for window in filteredWindows {
            let id = window.windowInfo[kCGWindowNumber as String] as? CGWindowID ?? 0
            lastSeenFrames[id] = window.windowFrame
        }
        // Windows on other Spaces are not on screen, so keep their history; only trim when it grows.
        if lastSeenFrames.count > 500 {
            let live = Set(filteredWindows.compactMap { $0.windowInfo[kCGWindowNumber as String] as? CGWindowID })
            lastSeenFrames = lastSeenFrames.filter { live.contains($0.key) }
            pendingFits = pendingFits.filter { live.contains($0.key) }
            fittedWindows = fittedWindows.filter { live.contains($0.key) }
        }

        // dockAreas come from dockFrame() which uses NSScreen.visibleFrame — AppKit coords
        // (origin at bottom-left of main screen, Y increases upward).
        // CGWindowListCopyWindowInfo returns bounds in CG/Quartz coords
        // (origin at top-left of main screen, Y increases downward).
        // Convert all dock areas to CG coords once so intersection math is correct.
        let mainScreenHeight = NSScreen.screens.first?.frame.height ?? 0
        let dockAreasCG: [NSScreen: CGRect] = dockAreas.mapValues { appkitRect in
            CGRect(
                x: appkitRect.minX,
                y: mainScreenHeight - appkitRect.maxY,
                width: appkitRect.width,
                height: appkitRect.height
            )
        }

        for filteredWindow in filteredWindows {
            let windowFrame = filteredWindow.windowFrame  // CG coords
            let windowID = filteredWindow.windowInfo[kCGWindowNumber as String] as? CGWindowID ?? 0
            let previous = previousFrames[windowID]

            // Only windows whose size changed (maximised, zoomed, resized, tiled, new) are fitted;
            // a window that was only moved stays where the user put it, even over the taskbar.
            // Wait until the change settles (same frame on two scans): acting in the middle of a
            // zoom animation loses to the animation, and the AX window can't be matched yet.
            if let previous, !Self.sameSize(previous, windowFrame) || pendingFits[windowID] != nil {
                if pendingFits[windowID] == nil { pendingFits[windowID] = previous }
                if previous != windowFrame && !force { continue }
            } else if previous == nil {
                // New window: check it on the next scan, once it has settled (null = no earlier frame).
                pendingFits[windowID] = .null
                if !force { continue }
            } else if !force {
                continue
            }
            let frameBeforeChange = pendingFits.removeValue(forKey: windowID).flatMap { $0.isNull ? nil : $0 }

            if let rejected = rejectedAdjustments[windowID], rejected.frame == windowFrame,
               rejected.attempts >= Self.maxAdjustmentAttempts {
                continue
            }

            for (screen, dockAreaCG) in dockAreasCG {
                let screenFrameCG = CGRect(
                    x: screen.frame.minX,
                    y: mainScreenHeight - screen.frame.maxY,
                    width: screen.frame.width,
                    height: screen.frame.height
                )

                guard screenFrameCG.intersects(windowFrame) && windowFrame.intersects(dockAreaCG) else {
                    continue
                }
                // Partly below the screen's bottom edge: the user dragged it there on purpose.
                if windowFrame.maxY > screenFrameCG.maxY + 1 { continue }
                guard let app = Self.adjustableApp(pid: filteredWindow.pid) else { continue }

                // Boundaries in CG coords derived from visibleFrame (which excludes menu bar
                // and macOS Dock). Windows cannot be placed above the menu bar — macOS silently
                // snaps them back — so availableHeight must account for it.
                let menuBarCGBottom = mainScreenHeight - screen.visibleFrame.maxY
                let bottomBoundaryCG = mainScreenHeight - screen.visibleFrame.minY

                var (newFrame, resized) = fit(windowFrame, dockAreaCG: dockAreaCG,
                                              screenFrameCG: screenFrameCG,
                                              menuBarCGBottom: menuBarCGBottom,
                                              bottomBoundaryCG: bottomBoundaryCG)

                // A double-click / green button on a window we had already fitted: macOS no longer
                // sees it as zoomed (we shrank it), so it zooms it again and the fit would put it
                // right back. Treat that as "restore" and return it to its size before the fit.
                var restoring = false
                if let record = fittedWindows[windowID], let frameBeforeChange,
                   Self.approxEqual(frameBeforeChange, record.fitted),
                   Self.approxEqual(newFrame, record.fitted) {
                    let restored = fit(record.before, dockAreaCG: dockAreaCG,
                                       screenFrameCG: screenFrameCG,
                                       menuBarCGBottom: menuBarCGBottom,
                                       bottomBoundaryCG: bottomBoundaryCG).frame
                    if !Self.approxEqual(restored, record.fitted) {
                        newFrame = restored
                        resized = true
                        restoring = true
                    }
                    fittedWindows.removeValue(forKey: windowID)
                }

                guard newFrame != windowFrame else { continue }
                let previousAttempts = rejectedAdjustments[windowID].flatMap { $0.frame == windowFrame ? $0.attempts : nil } ?? 0
                rejectedAdjustments[windowID] = (windowFrame, previousAttempts + 1)

                AppLogger.shared.info("\(restoring ? "Restoring" : "Adjusting") window for \(app.localizedName ?? "Unknown") from \(windowFrame) to \(newFrame). Resized: \(resized)")

                guard let axWindow = findAXWindow(for: app.processIdentifier, windowID: windowID, matchingCGFrame: windowFrame) else {
                    AppLogger.shared.error("Could not find matching AX window for \(app.localizedName ?? "Unknown")")
                    continue
                }

                if resized {
                    if let sizeValue = AXValue.from(value: newFrame.size, type: .cgSize),
                       AXUIElementSetAttributeValue(axWindow, kAXSizeAttribute as CFString, sizeValue) == .success {
                        // Apps may round the size (e.g. terminals to whole rows): place by the real one.
                        var sizeRef: CFTypeRef?
                        if AXUIElementCopyAttributeValue(axWindow, kAXSizeAttribute as CFString, &sizeRef) == .success,
                           let sizeRef {
                            var actual = CGSize.zero
                            AXValueGetValue(sizeRef as! AXValue, .cgSize, &actual)
                            if actual.height > 0 {
                                newFrame.size = actual
                                if !restoring, dockPosition == .bottom {
                                    newFrame.origin.y = max(menuBarCGBottom, min(windowFrame.minY, dockAreaCG.minY - actual.height))
                                }
                            }
                        }
                    } else {
                        AppLogger.shared.error("Failed to resize window for \(app.localizedName ?? "Unknown")")
                    }
                }
                if let positionValue = AXValue.from(value: newFrame.origin, type: .cgPoint),
                   AXUIElementSetAttributeValue(axWindow, kAXPositionAttribute as CFString, positionValue) == .success {
                    AppLogger.shared.info("Successfully moved window for \(app.localizedName ?? "Unknown")")
                } else {
                    AppLogger.shared.error("Failed to move window for \(app.localizedName ?? "Unknown")")
                }

                // Our own move is not a user change: don't let the next scan treat it as one.
                lastSeenFrames[windowID] = newFrame
                if !restoring, resized, let frameBeforeChange,
                   !Self.approxEqual(frameBeforeChange, newFrame) {
                    fittedWindows[windowID] = (fitted: newFrame, before: frameBeforeChange)
                }
            }
        }
    }

    /// The frame that clears the taskbar: shrunk only as much as needed, moved only as far as needed.
    private func fit(_ windowFrame: CGRect, dockAreaCG: CGRect, screenFrameCG: CGRect,
                     menuBarCGBottom: CGFloat, bottomBoundaryCG: CGFloat) -> (frame: CGRect, resized: Bool) {
        var newFrame = windowFrame
        var resized = false
        let margin: CGFloat = 4
        guard windowFrame.intersects(dockAreaCG) else { return (newFrame, false) }

        if dockPosition == .bottom || dockPosition == .top {
            // No margin: a window touching the taskbar edge doesn't intersect it, and a
            // margin here showed up as a gap under the menu bar on maximised windows.
            let availableHeight: CGFloat = dockPosition == .bottom
                ? dockAreaCG.minY - menuBarCGBottom
                : bottomBoundaryCG - dockAreaCG.maxY
            if newFrame.height > availableHeight {
                newFrame.size.height = max(1, availableHeight)
                resized = true
            }
        } else {
            let availableWidth = screenFrameCG.width - dockAreaCG.width - margin
            if newFrame.width > availableWidth {
                newFrame.size.width = max(1, availableWidth)
                resized = true
            }
        }

        // Position window to clear the dock. For .bottom, clamp to menu bar so macOS
        // doesn't reject the position and snap the window back (causing an infinite loop).
        switch dockPosition {
        case .bottom:
            // Keep the top edge where it is (a maximised window stays under the menu bar);
            // move up only as far as needed to clear the taskbar.
            newFrame.origin.y = max(menuBarCGBottom, min(windowFrame.minY, dockAreaCG.minY - newFrame.height))
        case .top:
            newFrame.origin.y = dockAreaCG.maxY
        case .left:
            newFrame.origin.x = dockAreaCG.maxX + margin
        case .right:
            newFrame.origin.x = dockAreaCG.minX - newFrame.width
        }
        return (newFrame, resized)
    }

    private static func sameSize(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.width - b.width) < 1 && abs(a.height - b.height) < 1
    }

    private static func approxEqual(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 3 && abs(a.minY - b.minY) < 3 &&
            abs(a.width - b.width) < 3 && abs(a.height - b.height) < 3
    }

    /// NSRunningApplication lookup is an IPC round-trip, so it runs only for windows touching a dock area.
    private static func adjustableApp(pid: pid_t) -> NSRunningApplication? {
        guard let app = NSRunningApplication(processIdentifier: pid),
              app.activationPolicy == .regular,
              app.bundleIdentifier != Bundle.main.bundleIdentifier,
              !app.isTerminated,
              !app.isHidden else { return nil }
        return app
    }

    private func windowFrames(in windowList: [[String: Any]]) -> [CGWindowID: CGRect] {
        var frames: [CGWindowID: CGRect] = [:]
        for info in windowList {
            guard let windowID = info[kCGWindowNumber as String] as? CGWindowID,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let frame = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else { continue }
            frames[windowID] = frame
        }
        return frames
    }

    /// Keeps a rejection only while the window still sits at the frame we failed to move it from.
    private func pruneRejectedAdjustments(liveWindowFrames: [CGWindowID: CGRect]) {
        rejectedAdjustments = rejectedAdjustments.filter { windowID, rejected in
            liveWindowFrames[windowID] == rejected.frame
        }
    }

    // Finds the AX window element whose on-screen position matches the given CGWindow frame.
    // CGWindowList and AX both use CG coords (top-left origin, Y down), so positions are
    // directly comparable. The focused-window shortcut is tried first for speed; if that
    // misses, all app windows are enumerated and matched by origin with a small tolerance.
    private func findAXWindow(for pid: pid_t, windowID: CGWindowID, matchingCGFrame frame: CGRect) -> AXUIElement? {
        let axApp = AXUIElementCreateApplication(pid)

        // Exact match by window number first (private API, also used by AppManager).
        var windowsByID: CFTypeRef?
        if windowID != 0,
           AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsByID) == .success,
           let axWindows = windowsByID as? [AXUIElement] {
            for axWindow in axWindows {
                var wid: CGWindowID = 0
                if _AXUIElementGetWindow(axWindow, &wid) == .success, wid == windowID { return axWindow }
            }
        }

        func axOrigin(of axWindow: AXUIElement) -> CGPoint? {
            var posRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(axWindow, kAXPositionAttribute as CFString, &posRef) == .success,
                  let posValue = posRef else { return nil }
            var point = CGPoint.zero
            AXValueGetValue(posValue as! AXValue, .cgPoint, &point)
            return point
        }

        func matches(_ axWindow: AXUIElement) -> Bool {
            guard let pos = axOrigin(of: axWindow) else { return false }
            return abs(pos.x - frame.origin.x) < 5 && abs(pos.y - frame.origin.y) < 5
        }

        // Fast path: check focused window first
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
           let focused = focusedRef,
           matches(focused as! AXUIElement) {
            return (focused as! AXUIElement)
        }

        // Slow path: enumerate all windows
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let axWindows = windowsRef as? [AXUIElement] else { return nil }

        return axWindows.first { matches($0) }
    }
}

extension AXValue {
    static func from(value: CGPoint, type: AXValueType) -> AXValue? {
        var point = value
        return AXValueCreate(type, &point)
    }
    
    static func from(value: CGSize, type: AXValueType) -> AXValue? {
        var size = value
        return AXValueCreate(type, &size)
    }
}