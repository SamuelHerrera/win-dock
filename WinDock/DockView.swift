import SwiftUI
import AppKit

struct DockView: View {
    @ObservedObject var appManager: AppManager
    @State private var showingPreview = false
    @State private var previewWindow: NSWindow?
    @State private var showStartMenu = false
    @State private var dragOverIndex: Int? = nil
    /// Each app icon's frame in the "dockBar" space, so a drop anywhere on the bar maps to a slot.
    @State private var iconFrames: [Int: CGRect] = [:]
    @AppStorage("dockPosition") private var dockPosition: DockPosition = .bottom
    @AppStorage("dockSize") private var dockSize: DockSize = .medium
    @AppStorage("centerTaskbarIcons") private var centerTaskbarIcons = true
    @AppStorage("showSystemTray") private var showSystemTray = true
    @AppStorage("showTaskView") private var showTaskView = true
    @AppStorage("showLabels") private var showLabels = false
    @AppStorage("useSmallTaskbarButtons") private var useSmallTaskbarButtons = false
    @AppStorage("taskbarTransparency") private var taskbarTransparency = 0.95
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        GeometryReader { geometry in
            dockMainContent(geometry: geometry)
        }
        .background(Color.clear)
    }
    
    // Pure, cheap computation — safe to evaluate during `body`. Never mutate state here.
    private var backgroundMaterial: some ShapeStyle {
        if reduceTransparency {
            return AnyShapeStyle(Color(NSColor.windowBackgroundColor))
        }
        let currentTransparency = taskbarTransparency
        if currentTransparency >= 0.95 {
            return AnyShapeStyle(.regularMaterial)
        } else if currentTransparency >= 0.7 {
            return AnyShapeStyle(.thinMaterial)
        } else {
            return AnyShapeStyle(Color(NSColor.windowBackgroundColor))
        }
    }

    @ViewBuilder
    private func dockMainContent(geometry: GeometryProxy) -> some View {
        ZStack(alignment: .bottom) {
            // Windows 11-style taskbar background with rounded corners and modern materials
            RoundedRectangle(cornerRadius: dockPosition == .bottom || dockPosition == .top ? 0 : 12)
                .fill(backgroundMaterial)
                .opacity(reduceTransparency ? 1.0 : taskbarTransparency)
                .frame(width: geometry.size.width, height: dockSize.barHeight)
                .overlay(
                    RoundedRectangle(cornerRadius: dockPosition == .bottom || dockPosition == .top ? 0 : 12)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(0.08),
                                    Color.clear,
                                    Color.black.opacity(0.03)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: dockPosition == .bottom || dockPosition == .top ? 0 : 12)
                        .stroke(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(0.15),
                                    Color.clear,
                                    Color.black.opacity(0.08)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.5
                        )
                )
                .shadow(color: Color.black.opacity(0.12), radius: 12, x: 0, y: dockPosition == .bottom ? -3 : 3)
                .contentShape(Rectangle())
                .onTapGesture {
                    // Single click - do nothing or handle focus
                }
                .simultaneousGesture(
                    TapGesture(count: 2).onEnded { _ in
                        // Double-click to show desktop
                        showDesktop()
                    }
                )
                .contextMenu {
                    DockContextMenuView(appManager: appManager)
                }

            // Main taskbar content
            HStack(spacing: 0) {
                // Left side - Start button
                HStack(spacing: 4) {
                    StartButton()
                    
                    // Task View button (optional)
                    if showTaskView {
                        TaskViewButton()
                    }
                    
                    // Search button (optional)
                    SearchButton()
                }
                .padding(.leading, 8)
                
                // Center - App icons
                if centerTaskbarIcons && (dockPosition == .bottom || dockPosition == .top) {
                    Spacer()
                    dockIconsSection
                    Spacer()
                } else if dockPosition == .bottom || dockPosition == .top {
                    // Left-aligned icons for horizontal dock
                    dockIconsSection
                    Spacer()
                } else {
                    // For vertical docks (left/right), always center
                    Spacer(minLength: 12)
                    dockIconsSection
                    Spacer()
                }
                
                // Right side - Claude section (Settings › Claude), then the system tray
                ClaudeSectionView()
                    .padding(.trailing, 8)
                SystemTrayView()
                    .padding(.trailing, 8)
            }
            .frame(width: geometry.size.width, height: dockSize.barHeight)
            .coordinateSpace(name: "dockBar")
            .onPreferenceChange(DockIconFramesKey.self) { iconFrames = $0 }
            // One drop target for the whole bar: the slot comes from the pointer position, so
            // dropping well past the last icon still means "last" (thin per-gap zones missed it).
            .onDrop(of: DockDropDelegate.types, delegate: DockDropDelegate(
                appManager: appManager,
                insertionIndex: { insertionIndex(at: $0) },
                onDragOver: { dragOverIndex = $0 }
            ))
            .onReceive(NotificationCenter.default.publisher(for: TrackingNSView.dragSessionEnded)) { _ in
                dragOverIndex = nil
            }
        }
    }

    /// Slot before the first icon whose centre is past the pointer; past them all, the end.
    private func insertionIndex(at location: CGPoint) -> Int {
        let horizontal = dockPosition == .bottom || dockPosition == .top
        let count = appManager.dockApps.count
        for index in 0..<count {
            guard let frame = iconFrames[index] else { continue }
            if horizontal ? location.x < frame.midX : location.y < frame.midY {
                return index
            }
        }
        return count
    }
    
    private func showDesktop() {
        let script = """
        tell application "System Events"
            key code 103 using {command down}
        end tell
        """
        executeAppleScript(script)
    }
    
    @discardableResult
    private func executeAppleScript(_ script: String) -> Bool {
        return AppLogger.executeAppleScript(script, description: "DockView") != nil
    }

    @ViewBuilder
    private var dockIconsSection: some View {
        if dockPosition == .bottom || dockPosition == .top {
            HStack(spacing: 2) {
                ForEach(Array(appManager.dockApps.enumerated()), id: \.element.id) { index, app in
                    HStack(spacing: 0) {
                        // Insertion indicator before the icon
                        Rectangle()
                            .fill(Color.accentColor)
                            .frame(width: 3, height: 40)
                            .opacity(dragOverIndex == index ? 0.8 : 0.0)
                            .animation(.easeInOut(duration: 0.15), value: dragOverIndex)
                        
                        AppDockItem(
                            app: app,
                            iconSize: dockSize.iconSize,
                            appManager: appManager
                        )
                        .background(iconFrameReader(index: index))
                    }
                }
                
                // Insertion indicator after the last icon (the drop target is the whole bar)
                Rectangle()
                    .fill(Color.accentColor)
                    .frame(width: 3, height: 40)
                    .opacity(dragOverIndex == appManager.dockApps.count ? 0.8 : 0.0)
                    .animation(.easeInOut(duration: 0.15), value: dragOverIndex)
            }
        } else {
            VStack(spacing: 2) {
                ForEach(Array(appManager.dockApps.enumerated()), id: \.element.id) { index, app in
                    VStack(spacing: 0) {
                        // Insertion indicator before the icon
                        Rectangle()
                            .fill(Color.accentColor)
                            .frame(width: 40, height: 3)
                            .opacity(dragOverIndex == index ? 0.8 : 0.0)
                            .animation(.easeInOut(duration: 0.15), value: dragOverIndex)
                        
                        AppDockItem(
                            app: app,
                            iconSize: dockSize.iconSize,
                            appManager: appManager
                        )
                        .background(iconFrameReader(index: index))
                    }
                }
                
                // Insertion indicator after the last icon (the drop target is the whole bar)
                Rectangle()
                    .fill(Color.accentColor)
                    .frame(width: 40, height: 3)
                    .opacity(dragOverIndex == appManager.dockApps.count ? 0.8 : 0.0)
                    .animation(.easeInOut(duration: 0.15), value: dragOverIndex)
            }
        }
    }
}

struct DockIconFramesKey: PreferenceKey {
    static var defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

extension DockView {
    fileprivate func iconFrameReader(index: Int) -> some View {
        GeometryReader { proxy in
            Color.clear.preference(key: DockIconFramesKey.self,
                                   value: [index: proxy.frame(in: .named("dockBar"))])
        }
    }
}

/// Drop delegate for the whole taskbar: reorders the dragged app into the slot under the pointer.
struct DockDropDelegate: DropDelegate {
    static let types = ["public.plain-text", "com.windock.app-item"]

    let appManager: AppManager
    let insertionIndex: (CGPoint) -> Int
    let onDragOver: (Int?) -> Void

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: Self.types)
    }

    func dropEntered(info: DropInfo) {
        onDragOver(insertionIndex(info.location))
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        onDragOver(insertionIndex(info.location))
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        onDragOver(nil)
    }

    func performDrop(info: DropInfo) -> Bool {
        let targetIndex = insertionIndex(info.location)
        onDragOver(nil)
        
        // Try custom app-item type first for more reliable data
        let providers = info.itemProviders(for: ["com.windock.app-item", "public.plain-text"])
        guard let provider = providers.first else { 
            AppLogger.shared.error("No item provider found")
            return false 
        }
        
        // Handle custom app-item type first
        if provider.hasItemConformingToTypeIdentifier("com.windock.app-item") {
            AppLogger.shared.info("Loading item with com.windock.app-item type")
            
            provider.loadDataRepresentation(forTypeIdentifier: "com.windock.app-item") { (data, error) in
                if let error = error {
                    AppLogger.shared.error("Error loading app-item data: \(error)")
                    return
                }
                
                guard let data = data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: String],
                      let bundleIdentifier = json["bundleIdentifier"] else {
                    AppLogger.shared.error("Could not extract bundle identifier from app-item data")
                    return
                }
                
                AppLogger.shared.info("Processing drop for bundle identifier from app-item: \(bundleIdentifier)")
                self.processDrop(bundleIdentifier: bundleIdentifier, insertionIndex: targetIndex)
            }
        } else if provider.hasItemConformingToTypeIdentifier("public.plain-text") {
            AppLogger.shared.info("Loading item with public.plain-text type")
            
            provider.loadDataRepresentation(forTypeIdentifier: "public.plain-text") { (data, error) in
                if let error = error {
                    AppLogger.shared.error("Error loading plain-text data: \(error)")
                    return
                }
                
                guard let data = data,
                      let bundleIdentifier = String(data: data, encoding: .utf8) else {
                    AppLogger.shared.error("Could not extract bundle identifier from plain-text data")
                    return
                }
                
                AppLogger.shared.info("Processing drop for bundle identifier from plain-text: \(bundleIdentifier)")
                self.processDrop(bundleIdentifier: bundleIdentifier, insertionIndex: targetIndex)
            }
        }
        
        return true
    }
    
    private func processDrop(bundleIdentifier: String, insertionIndex: Int) {
        DispatchQueue.main.async {
            let currentApps = self.appManager.dockApps
            guard let draggedApp = currentApps.first(where: { $0.id == bundleIdentifier }) else {
                AppLogger.shared.error("Could not find dragged app with bundle identifier: \(bundleIdentifier)")
                AppLogger.shared.info("Available apps: \(currentApps.map { $0.bundleIdentifier })")
                return
            }
            
            guard let fromIndex = currentApps.firstIndex(where: { $0.id == draggedApp.id }) else {
                AppLogger.shared.error("Could not find index of dragged app")
                return
            }
            
            guard fromIndex != insertionIndex else {
                AppLogger.shared.info("Drop at same position, ignoring")
                return
            }
            
            AppLogger.shared.info("Moving app from index \(fromIndex) to insertion index \(insertionIndex)")

            // Pass the raw insertion index; moveApp applies the single off-by-one adjustment.
            self.appManager.moveApp(from: fromIndex, to: insertionIndex)
        }
    }
}