import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// The chat used by the Ask panel (A), docked panels (D) and popped-out chat windows.
struct ChatView: View {
    @ObservedObject var chat: ChatSession
    /// Header title; nil shows the chat's own (renamable) title.
    var title: String?
    var showsContext = false
    var onNewChat: (() -> Void)? = nil
    var onPopOut: (() -> Void)? = nil
    var onMinimize: (() -> Void)? = nil
    var onClose: (() -> Void)? = nil

    @FocusState private var inputFocused: Bool
    @State private var window = WindowHolder()

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ChatTranscript(chat: chat, showsContext: showsContext)
            Divider()
            input
        }
        .background(WindowReader(holder: window))
        .attachmentDropAndPaste(window: window) { chat.attach($0) }
        .onAppear {
            inputFocused = true
            // Focusing selects the whole field; put the caret after a kept draft so typing continues it.
            let holder = window
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                guard let editor = holder.window?.firstResponder as? NSTextView else { return }
                editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
            }
        }
        .onExitCommand { (onMinimize ?? onClose)?() }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkle")
                .foregroundStyle(Color(red: 0.85, green: 0.47, blue: 0.34))
            Text(title ?? chat.title)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
            Spacer()
            if let onNewChat {
                headerButton("square.and.pencil", "New chat", action: onNewChat)
            }
            if let onPopOut {
                headerButton("arrow.up.left.and.arrow.down.right", "Open in a window", action: onPopOut)
            }
            if let onMinimize {
                headerButton("minus", "Minimize", action: onMinimize)
            }
            if let onClose {
                headerButton("xmark", "Close", action: onClose)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private func headerButton(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
        .help(label)
        .accessibilityLabel(label)
    }

    private var input: some View {
        VStack(alignment: .leading, spacing: 6) {
            AttachmentStrip(urls: chat.attachments) { url in chat.attachments.removeAll { $0 == url } }
            inputRow
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
        .padding(10)
    }

    private var inputRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Ask anything…", text: $chat.draft, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...6)
                .focused($inputFocused)
                .onSubmit(send)
            if chat.isStreaming {
                Button(action: chat.stop) {
                    Image(systemName: "stop.circle.fill").font(.system(size: 18))
                }
                .buttonStyle(.plain)
                .help("Stop")
            } else {
                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 18))
                }
                .buttonStyle(.plain)
                .disabled(!chat.canSend)
                .help("Send (Return)")
            }
        }
    }

    private func send() { chat.sendDraft() }
}

/// Reads dropped or pasted files and images into file URLs for a chat.
enum ChatAttachments {
    static let dropTypes: [UTType] = [.fileURL, .image]

    static func isImage(_ url: URL) -> Bool {
        UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true
    }

    /// Copied files (Finder) first, else image data (a screenshot) saved as a PNG; nothing for plain text.
    @MainActor
    static func fromPasteboard(_ pasteboard: NSPasteboard) -> [URL] {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                             options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            return urls
        }
        let imageTypes: [NSPasteboard.PasteboardType] = [.png, .tiff]
        guard pasteboard.availableType(from: imageTypes) != nil,
              let type = pasteboard.availableType(from: imageTypes),
              let data = pasteboard.data(forType: type),
              let url = ChatSession.saveImage(data) else { return [] }
        return [url]
    }

    static func load(_ providers: [NSItemProvider], into attach: @escaping @MainActor ([URL]) -> Void) {
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url, url.isFileURL else { return }
                    DispatchQueue.main.async { MainActor.assumeIsolated { attach([url]) } }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    guard let data, let url = ChatSession.saveImage(data) else { return }
                    DispatchQueue.main.async { MainActor.assumeIsolated { attach([url]) } }
                }
            }
        }
    }
}

/// Dropping files or images anywhere on the view, and ⌘V of an image or copied files in its window, attach them.
struct AttachmentDropAndPaste: ViewModifier {
    let window: WindowHolder
    let attach: @MainActor ([URL]) -> Void
    @State private var dropTargeted = false
    @State private var pasteMonitor: Any?

    func body(content: Content) -> some View {
        content
            .overlay {
                if dropTargeted {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.08)))
                        .overlay(Label("Drop to attach", systemImage: "paperclip")
                            .font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.accentColor))
                        .padding(4)
                        .allowsHitTesting(false)
                }
            }
            .onDrop(of: ChatAttachments.dropTypes, isTargeted: $dropTargeted) { providers in
                ChatAttachments.load(providers, into: attach)
                return true
            }
            .onAppear(perform: install)
            .onDisappear {
                if let pasteMonitor { NSEvent.removeMonitor(pasteMonitor) }
                pasteMonitor = nil
            }
    }

    /// Plain text still pastes as usual; only images and copied files are taken.
    private func install() {
        guard pasteMonitor == nil else { return }
        let holder = window
        let attach = attach
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.window != nil, event.window === holder.window,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.charactersIgnoringModifiers?.lowercased() == "v" else { return event }
            let files = ChatAttachments.fromPasteboard(.general)
            guard !files.isEmpty else { return event }
            attach(files)
            return nil
        }
    }
}

extension View {
    func attachmentDropAndPaste(window: WindowHolder, attach: @escaping @MainActor ([URL]) -> Void) -> some View {
        modifier(AttachmentDropAndPaste(window: window, attach: attach))
    }
}

/// A row of attachment chips (nothing when empty).
struct AttachmentStrip: View {
    let urls: [URL]
    let onRemove: (URL) -> Void

    var body: some View {
        if !urls.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(urls, id: \.self) { url in AttachmentChip(url: url) { onRemove(url) } }
                }
            }
        }
    }
}

/// An attached file above the input: a thumbnail for images, the file's icon otherwise, and a remove button.
struct AttachmentChip: View {
    let url: URL
    let onRemove: () -> Void

    private var thumbnail: NSImage {
        if let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image),
           let image = NSImage(contentsOf: url) { return image }
        return NSWorkspace.shared.icon(forFile: url.path)
    }

    var body: some View {
        HStack(spacing: 5) {
            Image(nsImage: thumbnail)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 24, height: 24)
                .clipShape(RoundedRectangle(cornerRadius: 4))
            Text(url.lastPathComponent)
                .font(.system(size: 11))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 120, alignment: .leading)
            Button(action: onRemove) {
                Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                    .frame(width: 14, height: 14).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Remove")
            .accessibilityLabel("Remove \(url.lastPathComponent)")
        }
        .padding(.leading, 3)
        .padding(.trailing, 4)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.08)))
        .help(url.path)
        .onTapGesture(count: 2) { NSWorkspace.shared.open(url) }
    }
}

/// Lets a SwiftUI view know its window (the paste monitor only acts on keys typed in this chat's window).
final class WindowHolder {
    weak var window: NSWindow?
}

struct WindowReader: NSViewRepresentable {
    let holder: WindowHolder

    func makeNSView(context: Context) -> NSView {
        let view = ReaderView()
        view.holder = holder
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        holder.window = nsView.window
    }

    final class ReaderView: NSView {
        var holder: WindowHolder?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            holder?.window = window
        }
    }
}

/// Messages, the context chip and the actions under the last answer.
struct ChatTranscript: View {
    @ObservedObject var chat: ChatSession
    var showsContext = false
    var placeholder = "Ask anything. Answers come from Claude Code with your own login."

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if showsContext, let context = chat.context {
                        HStack(spacing: 6) {
                            Image(systemName: "macwindow").font(.system(size: 10))
                            Text("Context: \(context.label)").lineLimit(1)
                            Button { chat.context = nil } label: {
                                Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                            }
                            .buttonStyle(.plain)
                            .help("Don't send this window as context")
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
                    }
                    if chat.messages.isEmpty {
                        Text(placeholder)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .padding(.top, 4)
                    }
                    ForEach(chat.messages) { message in
                        let isLast = message.id == chat.messages.last?.id
                        let streaming = chat.isStreaming && isLast
                        // While a tool runs with nothing written yet, the activity line below is the only loader.
                        if !(streaming && message.role == .assistant && chat.activity != nil
                             && ChatSession.withoutToolMarkup(message.text).isEmpty) {
                            MessageBubble(message: message, isStreaming: streaming,
                                          answer: !chat.isStreaming && isLast ? chat.lastAssistantText : nil,
                                          chat: chat)
                        }
                    }
                    if chat.isStreaming, let activity = chat.activity {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text(activity).lineLimit(1).truncationMode(.middle)
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: chat.messages) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
    }
}

struct MessageBubble: View {
    let message: ChatMessage
    var isStreaming = false
    /// The last answer: its copy / paste / continue buttons float on the bubble's corner.
    var answer: String? = nil
    var chat: ChatSession? = nil

    private var shown: String {
        message.role == .assistant ? ChatSession.withoutToolMarkup(message.text) : message.text
    }

    var body: some View {
        HStack {
            if message.role == .user { Spacer(minLength: 40) }
            Group {
                if message.role == .assistant && shown.isEmpty && isStreaming {
                    ProgressView().controlSize(.small)
                } else if message.role == .error {
                    Text(message.text).textSelection(.enabled)
                } else if !shown.isEmpty {
                    MarkdownView(text: shown, fontSize: 13)
                }
            }
            .font(.system(size: 13))
            .foregroundStyle(message.role == .error ? Color.red : Color.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .padding(.bottom, answer == nil ? 0 : 8)
            .background(RoundedRectangle(cornerRadius: 10).fill(background))
            .overlay(alignment: .bottomTrailing) {
                if let answer, let chat {
                    ChatActions(chat: chat, answer: answer).offset(x: -6, y: 14)
                }
            }
            if message.role != .user { Spacer(minLength: 24) }
        }
        .padding(.bottom, answer == nil ? 0 : 14)
    }

    private var background: Color {
        switch message.role {
        case .user: return Color.accentColor.opacity(0.22)
        case .assistant: return Color.primary.opacity(0.07)
        case .error: return Color.red.opacity(0.10)
        }
    }

    static func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }
}

struct ChatActions: View {
    @ObservedObject var chat: ChatSession
    let answer: String
    @State private var copied = false

    /// Small icon buttons in a floating pill: copy, paste into the app the user was in, continue in Claude Code.
    var body: some View {
        HStack(spacing: 1) {
            iconButton(copied ? "checkmark" : "doc.on.doc", copied ? "Copied" : "Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(answer, forType: .string)
                copied = true
            }
            if let context = chat.context {
                iconButton("text.insert", "Paste into \(context.appName)") { context.paste(answer) }
            }
            if chat.claudeSessionID != nil {
                iconButton("arrow.up.forward.app", "Continue in Claude Code") { chat.continueInClaudeCode() }
            }
        }
        .padding(2)
        .background(Capsule().fill(.regularMaterial))
        .overlay(Capsule().stroke(Color.primary.opacity(0.12)))
        .shadow(color: .black.opacity(0.25), radius: 4, y: 1)
    }

    private func iconButton(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .frame(width: 24, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help(label)
        .accessibilityLabel(label)
    }
}
