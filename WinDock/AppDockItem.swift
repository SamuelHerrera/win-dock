import SwiftUI
import AppKit

struct AppDockItem: View {
    let app: DockApp
    let iconSize: CGFloat
    let appManager: AppManager

    @AppStorage("showLabels") private var showLabels = false
    @AppStorage("dockSize") private var dockSize: DockSize = .medium
    @AppStorage("showWindowPreviews") private var showWindowPreviews = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false
    @State private var isDragging = false
    @State private var showWindowPreview = false
    @State private var isHoveringPreview = false
    @State private var hidePreviewTask: Task<Void, Never>?
    @State private var previewDebounceTask: Task<Void, Never>?
      
    private var iconFrame: CGFloat { 
        iconSize * 0.7 
    }
    
    private var totalHeight: CGFloat {
        showLabels ? 78 : dockSize.barHeight
    }

    var body: some View {
        VStack(spacing: 0) {
            iconSection
            // Fixed-height slot, so the icon sits in the same place whatever the indicator shows.
            runningIndicator
                .frame(height: 6)
            if showLabels {
                appLabel
            }
        }
        .frame(width: dockSize.isCompact ? 44 : 54, height: totalHeight)
        .background(backgroundStyle)
        .scaleEffect(reduceMotion ? 1.0 : isDragging ? 1.05 : isHovering ? 1.02 : 1.0)
        .opacity(isDragging ? 0.8 : 1.0)
        .contentShape(Rectangle())
        .background(
            MouseTrackingView(
                onMouseChange: { isInside in handleMouseTracking(isInside) },
                onClick: { clickCount in handleClick(clickCount: clickCount) },
                dragPayload: { dragPasteboardItem() },
                dragImage: app.icon,
                onDragChange: { dragging in isDragging = dragging }
            )
        )
        .popover(isPresented: $showWindowPreview, arrowEdge: .top) {
            WindowPreviewView(app: app, appManager: appManager)
                // Fixed frame ensures NSHostingView always reports the same
                // intrinsicContentSize to NSPopover, preventing the animated
                // resize that crashes in NSMoveHelper._doAnimation.
                .frame(width: previewPopoverWidth, height: 251)
                .background(
                    MouseTrackingView { isInside in
                        handlePreviewMouseTracking(isInside)
                    }
                )
        }
        .contextMenu {
            AppContextMenuView(app: app, appManager: appManager)
        }
        // No .onDrag: its start distance is AppKit's few points, so a slightly shaky click became a
        // reorder. The drag starts in TrackingNSView once the pointer moves past dragThreshold.
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isDragging)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: isHovering)
        .help(toolTip)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(app.name)
        .accessibilityValue(accessibilityStateDescription)
        .accessibilityHint(app.isRunning ? "Activates the app. Use the shortcut menu for more actions." : "Launches the app.")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { handleTap() }
        .onChange(of: showWindowPreview) { _, isShown in
            // When the popover closes for any reason (including a programmatic dismiss
            // such as clicking a window thumbnail), the inner tracking view may never
            // emit mouseExited. Clear the preview-hover flag here so it can't stay stuck
            // true and block all future hide tasks.
            if !isShown {
                isHoveringPreview = false
            }
        }
        .onDisappear {
            // Cancel pending work so tasks don't mutate state on a removed view.
            mouseTrackingTask?.cancel()
            previewDebounceTask?.cancel()
            hidePreviewTask?.cancel()
            isHoveringPreview = false
        }
    }
    
    // MARK: - View Components
    
    /// Quiet macOS-style plate: only on hover or drag, and inset so it never touches the bar's edges.
    private var backgroundStyle: some View {
        let opacity: Double = isDragging ? 0.18 : isHovering ? 0.10 : 0
        return RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(Color.primary.opacity(opacity))
            .padding(.vertical, 3)
            .padding(.horizontal, 2)
            .animation(.easeOut(duration: 0.08), value: isHovering)
    }

    private var iconSection: some View {
        ZStack {
            // App icon with brightness effect
            if let icon = app.icon {
                Image(nsImage: icon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: iconFrame, height: iconFrame)
                    .brightness(isHovering ? 0.1 : 0.0)
                    .animation(.easeOut(duration: 0.1), value: isHovering)
            }
                        
            // Notification badge (top-right)
            if app.hasNotifications && app.notificationCount != 0 {
                notificationBadge
            }

            // Chrome profile picture (bottom-right)
            if let profile = app.profile {
                profileBadge(profile)
            }
            
            // Window count badge (bottom-right) - only show if more than 1 window
            // if app.windowCount > 1 {
            //     windowCountBadge
            // }
        }
    }
    
    private func profileBadge(_ profile: ChromeProfile) -> some View {
        let size = max(12, iconFrame * 0.5)
        return Group {
            if let image = profile.image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    Circle().fill(Color.gray)
                    Text(profile.initial)
                        .font(.system(size: size * 0.6, weight: .semibold))
                        .foregroundColor(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().stroke(Color.black.opacity(0.5), lineWidth: 1))
        .frame(width: iconFrame + size * 0.3, height: iconFrame + size * 0.3, alignment: .bottomTrailing)
    }

    /// Badge height follows the icon, so it stays small on the compact taskbar.
    private var badgeHeight: CGFloat { max(9, iconFrame * 0.42) }

    @ViewBuilder
    private var notificationBadge: some View {
        if app.notificationCount < 0 {
            // A badge without a number (e.g. Slack's unread dot): a plain red dot.
            let size = max(6, iconFrame * 0.3)
            VStack {
                HStack {
                    Spacer()
                    Circle()
                        .fill(Color.red)
                        .frame(width: size, height: size)
                        .overlay(Circle().stroke(Color.white, lineWidth: 1))
                        .offset(x: size * 0.3, y: -size * 0.3)
                }
                Spacer()
            }
            .frame(width: iconFrame, height: iconFrame)
        } else {
            numberBadge
        }
    }

    private var numberBadge: some View {
        let height = badgeHeight
        let text = app.notificationCount > 99 ? "99+" : "\(app.notificationCount)"
        return VStack {
            HStack {
                Spacer()
                Text(text)
                    .font(.system(size: height * 0.68, weight: .bold, design: .rounded))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .padding(.horizontal, text.count > 1 ? height * 0.25 : 0)
                    .frame(minWidth: height, minHeight: height, maxHeight: height)
                    .background(Capsule().fill(Color.red))
                    .overlay(Capsule().stroke(Color.white, lineWidth: 1))
                    .offset(x: height * 0.4, y: -height * 0.3)
            }
            Spacer()
        }
        .frame(width: iconFrame, height: iconFrame)
    }
    
    private var windowCountBadge: some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                ZStack {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.blue)
                        .frame(
                            width: app.windowCount > 9 ? 20 : 16,
                            height: 14
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(Color.white, lineWidth: 1)
                        )
                    
                    Text("\(app.windowCount)")
                        .font(.system(
                            size: 9,
                            weight: .semibold,
                            design: .rounded
                        ))
                        .foregroundColor(.white)
                        .lineLimit(1)
                }
                .offset(x: 2, y: 2)
            }
        }
    }
    
    /// Quiet pill: a short pill under the active app, a dot for apps with windows, a hollow dot
    /// for apps running with no windows (closed to the background), nothing when not running.
    /// Menu bar / background apps (no Dock presence) count as not running.
    @ViewBuilder
    private var runningIndicator: some View {
        let running = app.runningApplication?.activationPolicy == .regular
        ZStack {
            if app.isActive {
                Capsule()
                    .fill(Color.primary.opacity(0.9))
                    .frame(width: 14, height: 4)
            } else if running && app.hasWindows {
                Circle()
                    .fill(Color.primary.opacity(0.55))
                    .frame(width: 4, height: 4)
            } else if running {
                Circle()
                    .stroke(Color.primary.opacity(0.5), lineWidth: 1)
                    .frame(width: 4, height: 4)
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.75), value: app.isActive)
    }

    private var appLabel: some View {
        Text(app.name)
            .font(.system(size: 9))
            .foregroundColor(.primary)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: 60)
            .padding(.top, 2)
    }
    
    // MARK: - Computed Properties

    private var previewPopoverWidth: CGFloat {
        let itemWidth: CGFloat = 220
        let spacing: CGFloat = 12
        let padding: CGFloat = 32
        let displayCount = min(max(app.windowCount, 1), 5)
        return CGFloat(displayCount) * itemWidth + CGFloat(max(0, displayCount - 1)) * spacing + padding
    }

    private var accessibilityStateDescription: String {
        var parts: [String] = []
        if app.isRunning {
            parts.append(app.isActive ? "active" : "running")
            if app.windowCount > 0 {
                parts.append("\(app.windowCount) window\(app.windowCount == 1 ? "" : "s")")
            }
        } else {
            parts.append("not running")
        }
        if app.hasNotifications && app.notificationCount < 0 {
            parts.append("new activity")
        } else if app.hasNotifications && app.notificationCount > 0 {
            parts.append("\(app.notificationCount) notification\(app.notificationCount == 1 ? "" : "s")")
        }
        return parts.joined(separator: ", ")
    }

    private var toolTip: String {
        var tooltip = app.profile.map { "\(app.name) – \($0.name)" } ?? app.name
        if app.isRunning {
            if app.windowCount > 0 {
                tooltip += " (\(app.windowCount) window\(app.windowCount == 1 ? "" : "s"))"
            }
            if app.isActive {
                tooltip += " - Active"
            } else if app.runningApplication?.isHidden == true {
                tooltip += " - Hidden"
            }
        } else {
            tooltip += " - Click to launch"
        }
        return tooltip
    }
    
    // MARK: - Event Handlers
    
    @State private var mouseTrackingTask: Task<Void, Never>?
    
    private func handleMouseTracking(_ isInside: Bool) {
        // Cancel any previous tracking task
        mouseTrackingTask?.cancel()
        
        mouseTrackingTask = Task { @MainActor in
            // Small delay for debouncing
            try? await Task.sleep(for: .milliseconds(50))
            
            guard !Task.isCancelled else { return }
            
            let wasHovering = isHovering
            isHovering = isInside
            
            // Optimization: Only handle hover changes
            if wasHovering == isInside { return }
            
            if isInside {
                // Cancel any pending hide tasks
                hidePreviewTask?.cancel()
                
                // Debounce preview showing — always cancel and reschedule so quick hover
                // in/out cycles don't permanently suppress the preview.
                previewDebounceTask?.cancel()
                previewDebounceTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))

                    guard !Task.isCancelled, isHovering, showWindowPreviews else { return }

                    showWindowPreview = true
                }
            } else {
                // Cancel preview debounce when leaving
                previewDebounceTask?.cancel()

                // Create a new hide task with a short delay (allows moving onto the popover)
                hidePreviewTask?.cancel()
                hidePreviewTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(250))

                    guard !Task.isCancelled, !isHovering, !isHoveringPreview else { return }

                    withAnimation(.easeOut(duration: 0.1)) {
                        showWindowPreview = false
                    }
                }
            }
        }
    }
    
    private func handlePreviewMouseTracking(_ isInside: Bool) {
        // Track popover hover separately from dock-item hover so a pending dock-item
        // exit handler can't hide the preview while the cursor is over the popover.
        isHoveringPreview = isInside

        if isInside {
            // Cancel any pending hide task when entering preview
            hidePreviewTask?.cancel()
            hidePreviewTask = nil
        } else {
            // Only hide if we're also not hovering over the dock item
            // Add a delay to prevent flicker when moving between dock item and preview
            hidePreviewTask?.cancel()
            hidePreviewTask = Task { @MainActor in
                // Short delay to allow smooth transition between dock item and preview
                try? await Task.sleep(for: .milliseconds(250))

                guard !Task.isCancelled, !isHovering, !isHoveringPreview else { return }

                // Double-check both hover states before hiding
                withAnimation(.easeOut(duration: 0.2)) {
                    showWindowPreview = false
                }
            }
        }
    }
    
    private func handleClick(clickCount: Int) {
        // A real click proves no drag is under way.
        isDragging = false
        if clickCount == 2 {
            if app.isRunning {
                appManager.launchNewInstance(app)
            }
            return
        }
        // Synthetic clicks from automation tools can report a click count of 0.
        guard clickCount <= 1 else { return }
        previewDebounceTask?.cancel()
        handleTap()
    }

    private func handleTap() {
        if !app.isRunning {
            AppLogger.shared.info("AppDockItem handleTap for \(app.name), runningApplication is nil")
            appManager.activateApp(app)
            return
        }
        
        // A running app with no windows needs a reopen request, like the system Dock sends.
        if app.windows.isEmpty {
            AppLogger.shared.info("AppDockItem handleTap for \(app.name), no windows - reopening")
            appManager.activateApp(app)
            return
        }

        // A Chrome profile item: bring up that profile's windows, cycling while it's in front.
        if app.profile != nil {
            if app.isActive || (appManager.wasFrontmostBeforeDockClick(app) && app.windowCount > 1) {
                appManager.focusNextWindow(of: app)
            } else {
                appManager.focusWindow(windowID: app.windows[0].windowID, app: app)
            }
            return
        }

        // If app has multiple windows, show preview (or cycle windows when previews are off)
        if app.windowCount > 1 {
            AppLogger.shared.info("AppDockItem handleTap for \(app.name), windowCount > 1")
            if showWindowPreviews {
                showWindowPreview = true
            } else if appManager.wasFrontmostBeforeDockClick(app) {
                appManager.focusNextWindow(of: app)
            } else {
                appManager.activateApp(app)
            }
            return
        }

        // If app is not active, activate it (brings windows to front)
        if !appManager.wasFrontmostBeforeDockClick(app) {
            AppLogger.shared.info("AppDockItem handleTap for \(app.name), not active - activating")
            appManager.activateApp(app)
            return
        }
        
        // If app is hidden or minimized, restore it
        if app.isHidden || app.isMinimized {
            AppLogger.shared.info("AppDockItem handleTap for \(app.name), isHidden or isMinimized")
            appManager.activateApp(app)
            return
        }
        
        // App is active and visible, minimize/hide it
        AppLogger.shared.info("AppDockItem handleTap for \(app.name), isActive and visible - hiding")
        appManager.hideApp(app)
    }
    
    /// What a reorder drag carries: the app id as plain text, plus the custom app-item JSON.
    private func dragPasteboardItem() -> NSPasteboardWriting {
        let item = NSPasteboardItem()
        item.setString(app.id, forType: .string)
        let appInfo = [
            "bundleIdentifier": app.id,
            "name": app.name,
            "url": app.url?.absoluteString ?? ""
        ]
        if let data = try? JSONSerialization.data(withJSONObject: appInfo) {
            item.setData(data, forType: NSPasteboard.PasteboardType("com.windock.app-item"))
        }
        return item
    }
}

// MARK: - Mouse Tracking Helper

struct MouseTrackingView: NSViewRepresentable {
    let onMouseChange: (Bool) -> Void
    var onClick: ((Int) -> Void)? = nil
    /// Set to make the view a drag source (dock reordering).
    var dragPayload: (() -> NSPasteboardWriting)? = nil
    var dragImage: NSImage? = nil
    var onDragChange: ((Bool) -> Void)? = nil

    func makeNSView(context: Context) -> NSView {
        let view = TrackingNSView()
        update(view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let trackingView = nsView as? TrackingNSView {
            update(trackingView)
        }
    }

    private func update(_ view: TrackingNSView) {
        view.onMouseChange = onMouseChange
        view.onClick = onClick
        view.dragPayload = dragPayload
        view.dragImage = dragImage
        view.onDragChange = onDragChange
    }
}

class TrackingNSView: NSView, NSDraggingSource {
    var onMouseChange: ((Bool) -> Void)?
    var onClick: ((Int) -> Void)?
    var dragPayload: (() -> NSPasteboardWriting)?
    var dragImage: NSImage?
    var onDragChange: ((Bool) -> Void)?
    private var trackingArea: NSTrackingArea?
    private var clickMonitor: Any?
    /// Where the current press started inside this view; nil when it started elsewhere.
    private var mouseDownLocation: NSPoint?
    private var dragStarted = false
    /// How far (points) the pointer must travel with the button down before a press turns into a
    /// reorder drag. Anything less is still a click. AppKit's own drag start is only ~3 points.
    static let dragThreshold: CGFloat = 12
    static let dragSessionEnded = Notification.Name("WinDockDragSessionEnded")

    // Never take clicks from the SwiftUI content above this background view.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    // A local monitor still sees the click when an open preview popover consumes it to dismiss itself.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeClickMonitor()
        guard window != nil else { return }
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            self?.handleMouseEvent(event)
            return event
        }
    }

    /// Counts a click when the press and release both land inside this view and the pointer stayed
    /// within dragThreshold; past it, starts a reorder drag instead (when this view is a drag source).
    private func handleMouseEvent(_ event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let isInside = event.window === window && bounds.contains(point)
        switch event.type {
        case .leftMouseDown:
            mouseDownLocation = isInside ? point : nil
            dragStarted = false
        case .leftMouseDragged:
            guard !dragStarted, let downLocation = mouseDownLocation, let dragPayload,
                  event.window === window,
                  hypot(point.x - downLocation.x, point.y - downLocation.y) > Self.dragThreshold else { return }
            dragStarted = true
            startDrag(payload: dragPayload(), event: event, at: point)
        default:
            defer { mouseDownLocation = nil }
            guard !dragStarted, let onClick, isInside, let downLocation = mouseDownLocation,
                  hypot(point.x - downLocation.x, point.y - downLocation.y) <= Self.dragThreshold else { return }
            onClick(event.clickCount)
        }
    }

    private func startDrag(payload: NSPasteboardWriting, event: NSEvent, at point: NSPoint) {
        let item = NSDraggingItem(pasteboardWriter: payload)
        let side = min(bounds.width, bounds.height) * 0.7
        let frame = NSRect(x: point.x - side / 2, y: point.y - side / 2, width: side, height: side)
        item.setDraggingFrame(frame, contents: dragImage)
        onDragChange?(true)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    private func removeClickMonitor() {
        if let clickMonitor {
            NSEvent.removeMonitor(clickMonitor)
        }
        clickMonitor = nil
    }

    deinit {
        removeClickMonitor()
    }

    // MARK: NSDraggingSource

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        // Reordering only: dropping outside WinDock does nothing and the icon slides back.
        context == .withinApplication ? [.copy, .move, .generic] : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        // The drag loop eats the mouse-up, so clear the press here.
        mouseDownLocation = nil
        onDragChange?(false)
        // Drop targets can miss the end (e.g. a late dropUpdated); this always comes last.
        NotificationCenter.default.post(name: TrackingNSView.dragSessionEnded, object: nil)
    }
    
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        
        if let trackingArea = trackingArea {
            removeTrackingArea(trackingArea)
        }
        
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: nil
        )
        
        addTrackingArea(area)
        trackingArea = area
    }
    
    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onMouseChange?(true)
    }
    
    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onMouseChange?(false)
    }
}
