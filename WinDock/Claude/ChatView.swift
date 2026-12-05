import SwiftUI
import AppKit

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

    @State private var draft = ""
    @FocusState private var inputFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ChatTranscript(chat: chat, showsContext: showsContext)
            Divider()
            input
        }
        .onAppear { inputFocused = true }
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
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Ask anything…", text: $draft, axis: .vertical)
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
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .help("Send (Return)")
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
        .padding(10)
    }

    private func send() {
        let text = draft
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !chat.isStreaming else { return }
        draft = ""
        chat.send(text)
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
