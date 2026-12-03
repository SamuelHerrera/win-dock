import SwiftUI
import AppKit

struct SearchButton: View {
    @State private var isHovered = false
    @AppStorage("dockSize") private var dockSize: DockSize = .medium
    @State private var isPressed = false
    @AppStorage("searchAppChoice") private var searchAppChoice: SearchAppChoice = .spotlight
    
    var body: some View {
        Button(action: openSearchApp) {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(backgroundFill)
                    .frame(width: dockSize.isCompact ? 40 : 48, height: dockSize.isCompact ? 28 : 38)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(
                                isHovered ? Color.blue.opacity(0.4) : Color.clear, 
                                lineWidth: 0.5
                            )
                    )
                
                Image(systemName: "magnifyingglass")
                    .font(.system(size: dockSize.isCompact ? 13 : 16, weight: .medium))
                    .foregroundColor(.primary)
                    .brightness(isHovered ? 0.1 : 0.0)
            }
        }
        .buttonStyle(.plain)
        .scaleEffect(isPressed ? 0.96 : isHovered ? 1.02 : 1.0)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
        .onLongPressGesture(minimumDuration: 0, maximumDistance: .infinity, pressing: { pressing in
            withAnimation(.easeOut(duration: 0.08)) {
                isPressed = pressing
            }
        }, perform: {})
        .help("Search (\(searchAppChoice.displayName))")
    }
    
    private var backgroundFill: some ShapeStyle {
        if isPressed {
            return AnyShapeStyle(Color.blue.opacity(0.25))
        }
        if isHovered {
            return AnyShapeStyle(Color.blue.opacity(0.12))
        }
        return AnyShapeStyle(Color.clear)
    }
    
    private func openSearchApp() {
        switch searchAppChoice {
        case .spotlight:
            openSpotlight()
        case .raycast:
            openRaycast()
        case .alfred:
            openAlfred()
        }
    }
    
    private func openSpotlight() {
        // Press ⌘Space directly. This uses the Accessibility permission WinDock already has,
        // instead of System Events keystrokes, which macOS blocks without extra approval.
        let source = CGEventSource(stateID: .hidSystemState)
        let spaceKey: CGKeyCode = 49
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: spaceKey, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: spaceKey, keyDown: false) else { return }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }
    
    private func openRaycast() {
        if let raycastURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.raycast.macos") {
            NSWorkspace.shared.open(raycastURL)
        } else {
            // Fallback to Spotlight if Raycast is not installed
            openSpotlight()
        }
    }
    
    private func openAlfred() {
        if let alfredURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.runningwithcrayons.Alfred") {
            NSWorkspace.shared.open(alfredURL)
        } else {
            // Fallback to Spotlight if Alfred is not installed
            openSpotlight()
        }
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

#Preview {
    SearchButton()
        .preferredColorScheme(.light)
}
