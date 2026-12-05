import AppKit
import SwiftUI
import Carbon.HIToolbox

/// System-wide hotkeys through Carbon (no Accessibility needed).
final class GlobalHotKeys {
    static let shared = GlobalHotKeys()

    private var refs: [UInt32: EventHotKeyRef] = [:]
    private var actions: [UInt32: () -> Void] = [:]
    private var handlerInstalled = false
    private static let signature: OSType = 0x5744_4B43 // "WDKC"

    @discardableResult
    func register(id: UInt32, keyCode: Int, modifiers: Int, action: @escaping () -> Void) -> Bool {
        installHandlerIfNeeded()
        unregister(id: id)
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
        let status = RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), hotKeyID,
                                         GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else {
            AppLogger.shared.error("Hotkey \(id) could not be registered (status \(status)); another app may own it")
            return false
        }
        refs[id] = ref
        actions[id] = action
        return true
    }

    func unregister(id: UInt32) {
        if let ref = refs.removeValue(forKey: id) { UnregisterEventHotKey(ref) }
        actions[id] = nil
    }

    fileprivate func fire(_ id: UInt32) {
        DispatchQueue.main.async { self.actions[id]?() }
    }

    private func installHandlerIfNeeded() {
        guard !handlerInstalled else { return }
        handlerInstalled = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            if status == noErr { GlobalHotKeys.shared.fire(hotKeyID.id) }
            return noErr
        }, 1, &spec, nil, nil)
    }
}

/// Shared state of the taskbar's Claude section: which popover is open, hotkeys, and the mode in use.
@MainActor
final class ClaudeUI: ObservableObject {
    static let shared = ClaudeUI()

    @Published var askPresented = false
    @Published var commandPresented = false
    @Published private(set) var mode: ClaudeSectionMode = .current
    /// The command bar's "answer here" chat: a fresh one each time the bar opens.
    @Published private(set) var commandChat = ChatSession()
    @Published private(set) var hotKeyProblem: String?

    private enum HotKey: UInt32 { case ask = 1, command = 2 }
    private var defaultsObserver: NSObjectProtocol?

    private init() {}

    func start() {
        applyMode()
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                let mode = ClaudeSectionMode.current
                if mode != ClaudeUI.shared.mode { ClaudeUI.shared.applyMode() }
            }
        }
    }

    private func applyMode() {
        mode = .current
        askPresented = false
        commandPresented = false
        ChatPanelManager.shared.hideAll()
        if mode != .hub { SessionPanelManager.shared.hideAll() }
        GlobalHotKeys.shared.unregister(id: HotKey.ask.rawValue)
        GlobalHotKeys.shared.unregister(id: HotKey.command.rawValue)
        hotKeyProblem = nil
        switch mode {
        case .ask, .hub:
            if !GlobalHotKeys.shared.register(id: HotKey.ask.rawValue, keyCode: kVK_Space, modifiers: optionKey,
                                              action: { ClaudeUI.shared.toggleAsk() }) {
                hotKeyProblem = "⌥Space is taken by another app; use the Ask button."
            }
        case .command:
            if !GlobalHotKeys.shared.register(id: HotKey.command.rawValue, keyCode: kVK_Space,
                                              modifiers: cmdKey | shiftKey,
                                              action: { ClaudeUI.shared.toggleCommand() }) {
                hotKeyProblem = "⌘⇧Space is taken by another app; click the field instead."
            }
        default:
            break
        }
        if mode.usesAgentFeed { AgentStatusService.shared.start() }
        AppLogger.shared.info("Claude section mode: \(mode.rawValue)")
    }

    func toggleAsk() {
        if askPresented {
            askPresented = false
            return
        }
        // Read the front app before anything of ours can take focus.
        ChatStore.shared.askChat.context = ChatContext.captureFront()
        askPresented = true
    }

    func toggleCommand() {
        if commandPresented {
            commandPresented = false
            return
        }
        commandChat.stop()
        commandChat = ChatSession()
        commandChat.context = ChatContext.captureFront()
        commandPresented = true
    }
}

/// A borderless panel that can take typing without activating WinDock (like Spotlight).
final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Normal, movable windows for chats popped out of the Ask panel or a docked panel.
@MainActor
final class ChatWindowManager: NSObject, NSWindowDelegate {
    static let shared = ChatWindowManager()
    private var windows: [UUID: NSWindow] = [:]

    func show(_ chat: ChatSession) {
        if let window = windows[chat.id] {
            bringForward(window)
            return
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 560),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.title = chat.title
        window.isReleasedWhenClosed = false
        window.delegate = self
        let controller = NSHostingController(rootView: ChatView(chat: chat, title: chat.title)
            .frame(minWidth: 360, idealWidth: 460, minHeight: 420, idealHeight: 560))
        // Don't let the hosting controller shrink the window to the chat's minimum size.
        controller.sizingOptions = []
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 460, height: 560))
        window.center()
        windows[chat.id] = window
        bringForward(window)
    }

    /// WinDock is a background app, so asking to become active can be refused while another app is in front;
    /// the window is then ordered to the front regardless, so it never opens hidden behind that app.
    private func bringForward(_ window: NSWindow) {
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    func isShowing(_ chat: ChatSession) -> Bool { windows[chat.id]?.isVisible == true }

    func close(_ chat: ChatSession) {
        windows.removeValue(forKey: chat.id)?.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let id = windows.first(where: { $0.value === window })?.key else { return }
        windows[id] = nil
    }
}

/// The docked chat panels of mode D: one floating panel per open chat, side by side above the taskbar's right end.
@MainActor
final class ChatPanelManager: ObservableObject {
    static let shared = ChatPanelManager()

    @Published private(set) var openIDs: [UUID] = []
    private var panels: [UUID: KeyablePanel] = [:]
    static let size = NSSize(width: 320, height: 440)

    func isOpen(_ chat: ChatSession) -> Bool { openIDs.contains(chat.id) }

    func toggle(_ chat: ChatSession) {
        if ChatWindowManager.shared.isShowing(chat) {
            ChatWindowManager.shared.show(chat)
            return
        }
        isOpen(chat) ? hide(chat) : show(chat)
    }

    func show(_ chat: ChatSession) {
        let panel = panels[chat.id] ?? makePanel(for: chat)
        panels[chat.id] = panel
        if !openIDs.contains(chat.id) { openIDs.append(chat.id) }
        layout()
        panel.makeKeyAndOrderFront(nil)
    }

    func hide(_ chat: ChatSession) {
        panels[chat.id]?.orderOut(nil)
        openIDs.removeAll { $0 == chat.id }
        layout()
    }

    func hideAll() {
        for panel in panels.values { panel.orderOut(nil) }
        openIDs = []
    }

    func remove(_ chat: ChatSession) {
        hide(chat)
        panels.removeValue(forKey: chat.id)?.close()
        ChatWindowManager.shared.close(chat)
    }

    func popOut(_ chat: ChatSession) {
        hide(chat)
        ChatWindowManager.shared.show(chat)
    }

    private func makePanel(for chat: ChatSession) -> KeyablePanel {
        let panel = KeyablePanel(contentRect: NSRect(origin: .zero, size: Self.size),
                                 styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let view = ChatView(chat: chat, title: nil,
                            onPopOut: { [weak self] in self?.popOut(chat) },
                            onMinimize: { [weak self] in self?.hide(chat) })
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        panel.contentView = NSHostingView(rootView: view)
        return panel
    }

    /// Open panels sit side by side from the right edge, in the chips' order, just above the taskbar.
    private func layout() {
        guard let screen = Self.taskbarScreen else { return }
        let taskbarTop = Self.taskbarTop(on: screen)
        let order = ChatStore.shared.panelChats.map(\.id).filter { openIDs.contains($0) }
        let gap: CGFloat = 10
        for (index, id) in order.reversed().enumerated() {
            let x = screen.frame.maxX - gap - CGFloat(index + 1) * Self.size.width - CGFloat(index) * gap
            panels[id]?.setFrame(NSRect(x: max(screen.frame.minX + gap, x), y: taskbarTop + 8,
                                        width: Self.size.width, height: Self.size.height), display: true)
        }
    }

    static var taskbarScreen: NSScreen? {
        NSApp.windows.first { $0 is DockWindow && $0.isVisible }?.screen ?? NSScreen.main
    }

    static func taskbarTop(on screen: NSScreen) -> CGFloat {
        if let dock = NSApp.windows.first(where: { $0 is DockWindow && $0.screen == screen }) {
            return dock.frame.maxY
        }
        return screen.visibleFrame.minY
    }
}
