import SwiftUI

/// The Connected screen's Messages section (PROTOCOL.md §8.9). Shown ONLY while the phone shares the
/// `messages` capability (gated by the caller). A neutral-glass card with an "Open Messages…" control
/// that presents the full conversations + thread screen; opening it requests the first page. Purely a
/// projection of the injected `MessagesModel` — it never stores messaging truth. Clearly SMS (never
/// "iMessage").
struct MessagesPanel: View {
    let peerName: String
    /// Whether the live session can carry requests (only offer browsing while connected).
    let canOpen: Bool

    @Environment(MessagesModel.self) private var messages
    @Environment(\.compoteSnapshotMode) private var snapshotMode
    @State private var showingMessages = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Messages").font(.headline)
            HStack(spacing: 12) {
                Image(systemName: "message.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(Compote.Palette.statusConnected)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Read and reply to \(peerName)'s texts")
                        .font(.body.weight(.medium))
                    Text(canOpen ? "SMS conversations · send from your Mac"
                                 : "Reconnect to open messages")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                openButton
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 16))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(isPresented: $showingMessages) {
            MessagesView(peerName: peerName, onClose: { showingMessages = false })
                .environment(messages)
                .frame(minWidth: 720, minHeight: 560)
        }
    }

    @ViewBuilder private var openButton: some View {
        // `.buttonStyle` needs a hosting window; the offscreen snapshot path draws a styled label.
        if snapshotMode {
            openLabel
        } else {
            Button {
                messages.requestConversations()
                showingMessages = true
            } label: { openLabel }
                .buttonStyle(.plain)
                .disabled(!canOpen)
                .accessibilityLabel("Open \(peerName)'s messages")
        }
    }

    private var openLabel: some View {
        Text("Open Messages…")
            .font(.caption.weight(.semibold))
            .foregroundStyle(canOpen ? AnyShapeStyle(Compote.Palette.statusConnected) : AnyShapeStyle(.tertiary))
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background((canOpen ? Compote.Palette.statusConnected : .gray).opacity(0.12), in: .capsule)
            .overlay(Capsule().strokeBorder((canOpen ? Compote.Palette.statusConnected : .gray).opacity(0.30)))
    }
}

/// The full Messages screen: a two-column, iMessage-like layout that is clearly SMS (green/neutral
/// bubbles, never the blue "iMessage" style). Left: the conversation list (name/snippet/time/unread,
/// newest-first, infinite scroll). Right: the open thread's chat bubbles (inbound left / outbound
/// right, timestamps, older-page on scroll-up) plus a compose box. Neutral-glass styling consistent
/// with the app. Everything is held in memory only (never persisted).
struct MessagesView: View {
    let peerName: String
    var onClose: () -> Void = {}

    @Environment(MessagesModel.self) private var model
    @Environment(\.compoteSnapshotMode) private var snapshotMode

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                conversationColumn
                    .frame(width: 260)
                Divider()
                threadColumn
                    .frame(maxWidth: .infinity)
            }
        }
        .background(Compote.Palette.pageBackground)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Header

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Messages").font(.title2.weight(.semibold))
                Text("SMS from \(peerName)").font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            closeButton
        }
        .padding(16)
    }

    @ViewBuilder private var closeButton: some View {
        if snapshotMode {
            Image(systemName: "xmark.circle.fill").font(.system(size: 22)).foregroundStyle(.secondary)
        } else {
            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill").font(.system(size: 22)).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Close messages")
        }
    }

    // MARK: Conversation list (left)

    private var conversationColumn: some View {
        Group {
            if snapshotMode {
                VStack(spacing: 0) { conversationRows }
            } else {
                ScrollView { VStack(spacing: 0) { conversationRows } }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder private var conversationRows: some View {
        ForEach(model.conversations) { conversation in
            conversationRow(conversation)
                .onAppear { model.requestNextConversationsIfNeeded(reaching: conversation) }
            Divider().opacity(0.5)
        }
        if model.isLoadingConversations {
            ProgressView().controlSize(.small).padding(12)
        } else if model.conversations.isEmpty {
            Text("No conversations")
                .font(.callout).foregroundStyle(.secondary).padding(20)
        }
    }

    @ViewBuilder private func conversationRow(_ conversation: SmsConversationRow) -> some View {
        let selected = model.openThreadID == conversation.threadID
        let content = HStack(alignment: .top, spacing: 10) {
            avatar(conversation)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(conversation.title)
                        .font(.body.weight(.medium)).lineLimit(1)
                    Spacer(minLength: 0)
                    Text(SmsTime.short(conversation.dateMs))
                        .font(.caption2).foregroundStyle(.tertiary).monospacedDigit()
                }
                HStack(spacing: 6) {
                    Text(conversation.snippet.isEmpty ? " " : conversation.snippet)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    Spacer(minLength: 0)
                    if conversation.unreadCount > 0 { unreadBadge(conversation.unreadCount) }
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selected ? Compote.Palette.statusConnected.opacity(0.12) : .clear)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(rowAccessibility(conversation))

        if snapshotMode {
            content
        } else {
            content.onTapGesture { model.openThread(conversation) }
        }
    }

    private func avatar(_ conversation: SmsConversationRow) -> some View {
        ZStack {
            Circle().fill(.quaternary.opacity(0.6))
            Text(SmsTime.initials(conversation.title))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .frame(width: 34, height: 34)
    }

    private func unreadBadge(_ count: Int32) -> some View {
        Text("\(count)")
            .font(.caption2.weight(.bold)).monospacedDigit()
            .foregroundStyle(.white)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Compote.Palette.statusConnected, in: .capsule)
    }

    private func rowAccessibility(_ conversation: SmsConversationRow) -> String {
        var s = conversation.title
        if conversation.unreadCount > 0 { s += ", \(conversation.unreadCount) unread" }
        if !conversation.snippet.isEmpty { s += ". \(conversation.snippet)" }
        return s
    }

    // MARK: Thread (right)

    @ViewBuilder private var threadColumn: some View {
        if model.openThreadID == nil {
            emptyThread
        } else {
            VStack(spacing: 0) {
                if snapshotMode {
                    VStack(spacing: 0) { bubbleList }.padding(16)
                    Spacer(minLength: 0)
                } else {
                    ScrollView { VStack(spacing: 0) { bubbleList }.padding(16) }
                }
                Divider()
                ComposeBar(canSend: true, snapshotMode: snapshotMode) { text in model.send(body: text) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var emptyThread: some View {
        VStack(spacing: 10) {
            Image(systemName: "message")
                .font(.system(size: 34)).foregroundStyle(.tertiary)
            Text("Select a conversation")
                .font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var bubbleList: some View {
        if model.isLoadingThread && model.messages.isEmpty {
            ProgressView().controlSize(.small).padding(.top, 24)
        }
        ForEach(model.messages) { bubble in
            BubbleRow(bubble: bubble, snapshotMode: snapshotMode,
                      onRetry: { model.retry(bubble) })
                .onAppear { model.requestOlderIfNeeded(reaching: bubble) }
        }
    }
}

// MARK: - Bubble row

/// One chat bubble: inbound left (neutral glass), outbound right (SMS green — deliberately NOT the
/// blue "iMessage" style). A "sending…" hint or a "Not delivered · Retry" affordance is shown under an
/// outgoing bubble by its status.
private struct BubbleRow: View {
    let bubble: SmsBubble
    let snapshotMode: Bool
    let onRetry: () -> Void

    var body: some View {
        HStack {
            if bubble.inbound {
                VStack(alignment: .leading, spacing: 2) { bubbleContent; timestamp }
                Spacer(minLength: 40)
            } else {
                Spacer(minLength: 40)
                VStack(alignment: .trailing, spacing: 2) { bubbleContent; statusLine }
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(bubble.inbound ? "Received" : "Sent") at \(SmsTime.time(bubble.dateMs)): \(bubble.body)")
    }

    private var timestamp: some View {
        Text(SmsTime.time(bubble.dateMs))
            .font(.caption2).foregroundStyle(.tertiary).monospacedDigit()
            .padding(.horizontal, 4)
    }

    private var bubbleContent: some View {
        Text(bubble.body)
            .font(.callout)
            .foregroundStyle(bubble.inbound ? AnyShapeStyle(.primary) : AnyShapeStyle(.white))
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(bubbleFill, in: .rect(cornerRadius: 16))
            .frame(maxWidth: 360, alignment: bubble.inbound ? .leading : .trailing)
    }

    private var bubbleFill: some ShapeStyle {
        if bubble.inbound { return AnyShapeStyle(.quaternary.opacity(0.7)) }
        // Outgoing SMS: green (dimmed while still sending). Never iMessage blue.
        return AnyShapeStyle(Compote.Palette.statusConnected.opacity(bubble.status == .sending ? 0.55 : 1))
    }

    @ViewBuilder private var statusLine: some View {
        switch bubble.status {
        case .sending:
            Text("Sending…").font(.caption2).foregroundStyle(.tertiary).padding(.horizontal, 4)
        case .failed:
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.caption2).foregroundStyle(Compote.Palette.statusError)
                if snapshotMode {
                    Text("Not delivered · Retry")
                        .font(.caption2).foregroundStyle(Compote.Palette.statusError)
                } else {
                    Button(action: onRetry) {
                        Text("Not delivered · Retry")
                            .font(.caption2).foregroundStyle(Compote.Palette.statusError)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Message not delivered. Retry.")
                }
            }
            .padding(.horizontal, 4)
        case .sent, .received:
            Text(SmsTime.time(bubble.dateMs))
                .font(.caption2).foregroundStyle(.tertiary).monospacedDigit().padding(.horizontal, 4)
        }
    }
}

// MARK: - Compose bar

/// The compose box + Send control. Sends the trimmed text and clears the field. Green Send button to
/// stay consistent with the SMS (non-iMessage) styling.
private struct ComposeBar: View {
    let canSend: Bool
    let snapshotMode: Bool
    let onSend: (String) -> Void

    @State private var draft: String = ""

    var body: some View {
        HStack(spacing: 10) {
            field
            sendButton
        }
        .padding(12)
    }

    @ViewBuilder private var field: some View {
        // A live `TextField` needs a hosting window; the offscreen snapshot path draws a static field
        // (the live app always uses the real editable field).
        if snapshotMode {
            Text("Text message")
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 18))
                .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.white.opacity(0.10)))
        } else {
            TextField("Text message", text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...5)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 18))
                .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.white.opacity(0.10)))
        }
    }

    private var trimmed: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func send() {
        guard !trimmed.isEmpty else { return }
        onSend(draft)
        draft = ""
    }

    @ViewBuilder private var sendButton: some View {
        let enabled = !trimmed.isEmpty && canSend
        let label = Image(systemName: "arrow.up.circle.fill")
            .font(.system(size: 26))
            .foregroundStyle(enabled ? AnyShapeStyle(Compote.Palette.statusConnected) : AnyShapeStyle(.tertiary))
        if snapshotMode {
            label
        } else {
            Button(action: send) { label }
                .buttonStyle(.plain)
                .disabled(!enabled)
                .keyboardShortcut(.return, modifiers: [])
                .accessibilityLabel("Send message")
        }
    }
}

// MARK: - Time / initials helpers

/// Small display helpers for the Messages screen (no PII persisted; purely formatting).
enum SmsTime {
    /// A compact, relative-ish timestamp for a conversation row: "9:41 AM" today, "Yesterday",
    /// a weekday within the last week, else a short date.
    static func short(_ ms: Int64) -> String {
        guard ms > 0 else { return "" }
        let date = Date(timeIntervalSince1970: Double(ms) / 1000)
        let cal = Calendar.current
        let f = DateFormatter()
        if cal.isDateInToday(date) { f.dateFormat = "h:mm a"; return f.string(from: date) }
        if cal.isDateInYesterday(date) { return "Yesterday" }
        if let days = cal.dateComponents([.day], from: date, to: Date()).day, days < 7 {
            f.dateFormat = "EEE"; return f.string(from: date)
        }
        f.dateFormat = "M/d/yy"; return f.string(from: date)
    }

    /// A wall-clock time for a chat bubble ("9:41 AM").
    static func time(_ ms: Int64) -> String {
        guard ms > 0 else { return "" }
        let f = DateFormatter(); f.dateFormat = "h:mm a"
        return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    /// Up to two initials for the conversation avatar (from a display name; a digit for a number).
    static func initials(_ title: String) -> String {
        let words = title.split(separator: " ").prefix(2)
        let letters = words.compactMap { $0.first.map(String.init) }.joined()
        if !letters.trimmingCharacters(in: .letters.inverted).isEmpty { return letters.uppercased() }
        return title.first.map { String($0) } ?? "#"
    }
}
