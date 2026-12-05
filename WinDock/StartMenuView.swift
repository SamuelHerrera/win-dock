import SwiftUI
import AppKit

struct StartMenuView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var userProfile = UserProfileManager.shared

    @ObservedObject private var installed = InstalledAppsService.shared
    @State private var query = ""
    @State private var selection = 0
    @FocusState private var searchFocused: Bool

    private let columns = 6
    private var gridItems: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 4), count: columns)
    }

    private var visibleApps: [InstalledApp] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return installed.apps }
        // Names that start with the query first, then any name or bundle id that contains it.
        let starts = installed.apps.filter { $0.name.range(of: q, options: [.caseInsensitive, .diacriticInsensitive, .anchored]) != nil }
        // Also match the last part of the bundle id ("code" finds Visual Studio Code), not "com.…".
        let contains = installed.apps.filter {
            !starts.contains($0) &&
            ($0.name.localizedCaseInsensitiveContains(q) ||
             (q.count >= 3 && ($0.id.split(separator: ".").last.map { $0.localizedCaseInsensitiveContains(q) } ?? false)))
        }
        return starts + contains
    }

    var body: some View {
        VStack(spacing: 0) {
            searchField
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 10)

            HStack {
                Text(query.isEmpty ? "All apps" : "Results")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Text("\(visibleApps.count)")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 6)

            appGrid

            Divider()
            footer
        }
        .frame(width: 540, height: 600)
        .background(Color(NSColor.windowBackgroundColor))
        .onAppear {
            userProfile.loadUserProfile()
            installed.refresh()
            NSApp.activate()
            DispatchQueue.main.async { searchFocused = true }
        }
        .onDisappear(perform: restoreFrontAppIfNeeded)
        .onChange(of: query) { _, _ in selection = 0 }
    }

    // MARK: - Search

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundColor(.secondary)
            TextField("Search apps", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .focused($searchFocused)
                .onSubmit(launchSelection)
                .onKeyPress(.downArrow) { moveSelection(by: columns) }
                .onKeyPress(.upArrow) { moveSelection(by: -columns) }
                .onKeyPress(.rightArrow) { query.isEmpty ? moveSelection(by: 1) : .ignored }
                .onKeyPress(.leftArrow) { query.isEmpty ? moveSelection(by: -1) : .ignored }
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(NSColor.controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(searchFocused ? Color.accentColor.opacity(0.6) : Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func moveSelection(by delta: Int) -> KeyPress.Result {
        let count = visibleApps.count
        guard count > 0 else { return .ignored }
        selection = min(max(selection + delta, 0), count - 1)
        return .handled
    }

    private func launchSelection() {
        let apps = visibleApps
        guard apps.indices.contains(selection) else { return }
        launch(apps[selection])
    }

    private func launch(_ app: InstalledApp) {
        installed.launch(app)
        dismiss()
    }

    // MARK: - Apps

    private var appGrid: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if installed.apps.isEmpty {
                    ProgressView().padding(.top, 60)
                } else if visibleApps.isEmpty {
                    Text("No apps match \u{201C}\(query)\u{201D}")
                        .foregroundColor(.secondary)
                        .padding(.top, 60)
                } else {
                    LazyVGrid(columns: gridItems, spacing: 6) {
                        ForEach(Array(visibleApps.enumerated()), id: \.element.id) { index, app in
                            StartMenuAppTile(app: app, isSelected: index == selection && (!query.isEmpty || selection > 0)) {
                                launch(app)
                            }
                            .id(app.id)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
                }
            }
            .onChange(of: selection) { _, newValue in
                let apps = visibleApps
                guard apps.indices.contains(newValue) else { return }
                withAnimation(.easeOut(duration: 0.1)) { proxy.scrollTo(apps[newValue].id) }
            }
        }
    }

    // MARK: - Footer: account, quick settings, power

    private var footer: some View {
        HStack(spacing: 10) {
            avatar
            Text(getUserDisplayName())
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1)
            Spacer()

            Menu {
                Section("Windows") {
                    Button("Show Desktop", systemImage: "rectangle.dashed", action: showDesktop)
                    Button("Hide All Windows", systemImage: "eye.slash", action: hideAllWindows)
                    Button("Close All Windows", systemImage: "xmark.square", action: closeAllWindows)
                    Button("Mission Control", systemImage: "square.grid.3x3", action: openMissionControl)
                }
                Section("System") {
                    Menu {
                        Button("System Settings", systemImage: "gear", action: openSystemSettings)
                        Divider()
                        Button("Bluetooth", systemImage: "dot.radiowaves.left.and.right", action: openBluetoothSettings)
                        Button("Network", systemImage: "network", action: openNetworkSettings)
                    } label: {
                        Label("Settings", systemImage: "gear")
                    }
                    Menu {
                        Button("Finder", systemImage: "folder", action: openFinder)
                        Button("Terminal", systemImage: "terminal", action: openTerminal)
                        Button("Activity Monitor", systemImage: "chart.bar", action: openActivityMonitor)
                    } label: {
                        Label("Tools", systemImage: "wrench.and.screwdriver")
                    }
                }
                Section("WinDock") {
                    Button("WinDock Settings\u{2026}", systemImage: "slider.horizontal.3", action: openWinDockSettings)
                    Button("Quit WinDock", systemImage: "xmark.circle", action: quitWinDock)
                }
            } label: {
                Image(systemName: "gearshape")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Quick settings")

            Menu {
                Button("Lock Screen", systemImage: "lock", action: lockScreen)
                Button("Sleep", systemImage: "moon", action: sleep)
                Divider()
                Button("Log Out\u{2026}", systemImage: "rectangle.portrait.and.arrow.right", action: logOut)
                Button("Restart\u{2026}", systemImage: "arrow.clockwise", action: restart)
                Button("Shut Down\u{2026}", systemImage: "power", action: shutdown)
            } label: {
                Image(systemName: "power")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Power")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(Color(NSColor.controlBackgroundColor).opacity(0.6))
    }

    @ViewBuilder private var avatar: some View {
        if let profileImage = userProfile.userProfileImage {
            Image(nsImage: profileImage)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 26, height: 26)
                .clipShape(Circle())
        } else {
            Image(systemName: "person.crop.circle.fill")
                .font(.system(size: 24))
                .foregroundColor(.secondary)
        }
    }

    /// Opening the menu makes WinDock the active app. If closing it did not bring another app forward
    /// (Escape, click outside), give focus back to the app whose window is on top, so typing goes there.
    private func restoreFrontAppIfNeeded() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier else { return }
            let me = ProcessInfo.processInfo.processIdentifier
            guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
                  let pid = info.first(where: {
                      ($0[kCGWindowLayer as String] as? Int) == 0 && ($0[kCGWindowOwnerPID as String] as? pid_t) != me
                  })?[kCGWindowOwnerPID as String] as? pid_t,
                  let app = NSRunningApplication(processIdentifier: pid) else { return }
            NSApp.yieldActivation(to: app)
            app.activate()
        }
    }

    // MARK: - Actions
    private func getUserDisplayName() -> String {
        if #available(macOS 13.0, *) {
            return NSFullUserName()
        } else {
            return NSUserName()
        }
    }

    private func openBluetoothSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Bluetooth") {
            NSWorkspace.shared.open(url)
        }
        dismiss()
    }

    private func openNetworkSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.NetworkSettings") {
            NSWorkspace.shared.open(url)
        }
        dismiss()
    }

    private func openSystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:") {
            NSWorkspace.shared.open(url)
        }
        dismiss()
    }
    
    private func closeAllWindows() {
        let script = """
        tell application "System Events"
            set allProcesses to every process whose visible is true
            repeat with currentProcess in allProcesses
                if name of currentProcess is not "WinDock" and name of currentProcess is not "Finder" and name of currentProcess is not "System Events" then
                    try
                        click button 1 of every window of currentProcess
                    end try
                end if
            end repeat
        end tell
        """
        executeAppleScript(script)
        dismiss()
    }
    
    private func hideAllWindows() {
        let script = """
        tell application "System Events"
            set allProcesses to every process whose visible is true
            repeat with currentProcess in allProcesses
                if name of currentProcess is not "WinDock" and name of currentProcess is not "Finder" and name of currentProcess is not "System Events" then
                    try
                        set visible of currentProcess to false
                    end try
                end if
            end repeat
        end tell
        """
        executeAppleScript(script)
        dismiss()
    }
    
    private func showDesktop() {
        let script = """
        tell application "System Events"
            key code 103 using {command down}
        end tell
        """
        executeAppleScript(script)
        dismiss()
    }
    
    private func openActivityMonitor() {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor") {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
        dismiss()
    }
    
    private func openTerminal() {
        // Use the terminal chosen in Settings, falling back to Apple's Terminal.
        let chosen = UserDefaults.standard.string(forKey: "defaultTerminal") ?? "com.apple.Terminal"
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: chosen)
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
        dismiss()
    }
    
    private func openSystemPreferences() {
        if #available(macOS 13.0, *) {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:")!)
        } else {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") {
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            }
        }
        dismiss()
    }
    
    private func openFinder() {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder") {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
        dismiss()
    }
    
    private func openMissionControl() {
        let script = """
        tell application "System Events"
            key code 126 using {control down}
        end tell
        """
        executeAppleScript(script)
        dismiss()
    }
    
    private func openLaunchpad() {
        let script = """
        tell application "System Events"
            key code 131
        end tell
        """
        executeAppleScript(script)
        dismiss()
    }
      
    private func openWinDockSettings() {
        AppLogger.shared.info("Opening WinDock settings from StartMenuView")
        SettingsHelper.shared.requestOpenSettings()
        dismiss()
    }
    
    private func quitWinDock() {
        dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            NSApplication.shared.terminate(nil)
        }
    }
    
    private func sleep() {
        let script = """
        tell application "Finder"
            sleep
        end tell
        """
        executeAppleScript(script)
        dismiss()
    }
    
    private func restart() {
        let script = """
        tell application "System Events"
            restart
        end tell
        """
        executeAppleScript(script)
        dismiss()
    }
    
    private func shutdown() {
        let script = """
        tell application "System Events"
            shut down
        end tell
        """
        executeAppleScript(script)
        dismiss()
    }
    
    private func lockScreen() {
        let script = """
        tell application "System Events"
            keystroke "q" using {control down, command down}
        end tell
        """
        executeAppleScript(script)
        dismiss()
    }
    
    private func logOut() {
        let script = """
        tell application "System Events"
            log out
        end tell
        """
        executeAppleScript(script)
        dismiss()
    }
    
    private func executeAppleScript(_ script: String) {
        guard let appleScript = NSAppleScript(source: script) else { return }
        var error: NSDictionary?
        appleScript.executeAndReturnError(&error)
        if let error = error {
            AppLogger.shared.error("AppleScript error: \(error)")
        }
    }
}

struct StartMenuAppTile: View {
    let app: InstalledApp
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(nsImage: app.icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 40, height: 40)
                    .overlay(alignment: .bottomTrailing) {
                        if let remote = app.remote {
                            Image(systemName: remote == .phone ? "iphone" : "desktopcomputer")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 16, height: 16)
                                .background(Circle().fill(Color.accentColor))
                                .overlay(Circle().stroke(Color(NSColor.windowBackgroundColor), lineWidth: 1.5))
                                .offset(x: 3, y: 3)
                        }
                    }
                Text(app.name)
                    .font(.system(size: 11))
                    .foregroundColor(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .frame(height: 28, alignment: .top)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .padding(.horizontal, 2)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isSelected ? Color.accentColor.opacity(0.18)
                          : isHovered ? Color.primary.opacity(0.07) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(app.remote == nil ? app.name
              : "\(app.name) — \(app.remote == .phone ? "phone" : "computer") app, opens through TwinDesk")
        .onHover { isHovered = $0 }
        .contextMenu {
            Button("Open", action: action)
            if app.remote == nil {
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([app.url])
                }
            }
        }
    }
}

struct StartMenuButton: View {
    let title: String
    let icon: String
    let action: () -> Void
    
    @State private var isHovered = false
    
    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 14))
                    .foregroundColor(.accentColor)
                    .frame(width: 20, alignment: .center)
                
                Text(title)
                    .font(.system(size: 13))
                    .foregroundColor(.primary)
                
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(isHovered ? Color.accentColor.opacity(0.15) : Color.clear)
                    .overlay(
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(isHovered ? Color.accentColor.opacity(0.3) : Color.clear, lineWidth: 1)
                    )
                    .animation(.easeInOut(duration: 0.15), value: isHovered)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) {
                isHovered = hovering
            }
        }
    }
}

#Preview {
    StartMenuView()
        .preferredColorScheme(.light)
}
