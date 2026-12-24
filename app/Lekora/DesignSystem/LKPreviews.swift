import SwiftUI

// Xcode previews of the design system, for checking the look without a device.

#Preview("Components") {
    ScrollView {
        VStack(alignment: .leading, spacing: LK.Spacing.lg) {
            HStack {
                LKStatusBadge(.connected)
                LKStatusBadge(.connecting)
                LKStatusBadge(.offline)
            }
            LKCard {
                Text("A card on the raised surface.")
                    .font(LK.Typography.callout)
            }
            LKNotice(.progress, "Looking for your Hermes computer…")
            LKNotice(.warning, "Can't reach Hermes right now.")
            LKPrimaryButton("Scan QR Code", systemImage: "qrcode.viewfinder") {}
            LKSecondaryButton("Paste", systemImage: "doc.on.clipboard") {}
            LKSecondaryButton("Forget Host", systemImage: "xmark.circle", role: .destructive) {}
            LKTextField("lekora-pair://…", text: .constant(""))
        }
        .padding(LK.Spacing.lg)
    }
    .lkScreenBackground()
}

#Preview("Chat bubbles") {
    @Previewable @State var draft = ""
    @Previewable @FocusState var focused: Bool
    ScrollView {
        VStack(spacing: LK.Spacing.sm) {
            LKMessageBubble("What's on my calendar tomorrow?", from: .user)
            LKMessageBubble("You have two meetings: a design review at 10:00 and a call with Sam at 14:30.", from: .agent)
            LKMessageBubble("Move the call to Friday", from: .user, delivery: .sending)
            LKMessageBubble("Thanks!", from: .user, delivery: .failed("The agent could not take this message"))
        }
        .padding(LK.Spacing.lg)
    }
    .lkScreenBackground()
    .safeAreaBar(edge: .bottom) {
        LKComposer("Message Hermes Assistant", text: $draft, canSend: false, focus: $focused) {}
    }
}

#Preview("Setup screen") {
    SetupWizardView(gateway: GatewayClient(keychain: PreviewCredentialStore()))
}

/// Keeps previews away from the real Keychain.
private final class PreviewCredentialStore: CredentialStore {
    func save(key: String, value: String) throws {}
    func get(key: String) throws -> String? { nil }
    func delete(key: String) throws {}
}

#Preview("Streaming") {
    ScrollView {
        VStack(spacing: LK.Spacing.sm) {
            LKSystemNotice("♻️ Gateway online — Hermes is back and ready.")
            LKMessageBubble("I need you to find me the best ramen place in Cedar Park and explain why it's the best", from: .user)
            LKMessageBubble("\n\nCarl's on it — researching Cedar Park ramen now, back with the pick shortly.\n\n", from: .agent)
            LKSystemNotice("✅ Background task finished — `cd /home/phillip/.hermes/cache/scratch && hermes -p carl -z \"$(cat carl-ramen-c…` (7m 19s)")
            LKMessageBubble("**Ramen512** — 1420 Cypress Creek Rd Ste 300. 4.6 stars, the *highest* of the four.\n\nWhy it wins:\n- It's the only actual ramen shop in Cedar Park.\n- Everything's made downstairs — see [their menu](https://example.com).", from: .agent, delivery: .streaming)
            LKTypingIndicator(status: "Default is using browser_exec…", since: Date().addingTimeInterval(-12 * 60))
        }
        .padding(LK.Spacing.lg)
    }
    .lkScreenBackground()
}

#if canImport(UIKit)
#Preview("Message bar that takes pasted photos") {
    @Previewable @State var empty = ""
    @Previewable @State var long = "A longer message that wraps onto a second line so the bar grows with it, like Messages does."
    @Previewable @FocusState var focused: Bool
    VStack(spacing: 0) {
        Spacer()
        let commands = ["new", "model", "reasoning", "fast", "approvals", "summarize", "research", "voice", "status"]
            .map { SlashCommand(name: $0, description: "What /\($0) does, in a few words") }
        LKCommandSuggestions(LKCommandMatcher.suggestions(for: "/", commands: commands)) { _ in }
        LKComposer("Message Default", text: $long, canSend: true, focus: $focused, onPaste: { _ in }) {}
        LKComposer("Message Default", text: $empty, canSend: false, focus: $focused,
                   accessory: AnyView(Image(systemName: "plus").frame(width: 44, height: 44)),
                   action: AnyView(Image(systemName: "waveform").frame(width: 32, height: 32)), onPaste: { _ in }) {}
    }
}
#endif

#Preview("Audio file") {
    VStack(spacing: LK.Spacing.md) {
        LKAudioFileBubble(ChatFile(file_id: "f1", name: "intro-jingle.mp3", mime: "audio/mpeg", size: 412_000, kind: "audio"),
                          fromUser: false, isPlaying: true, progress: 0.35, loading: false, onToggle: {}, onSeek: { _ in })
        LKAudioFileBubble(ChatFile(file_id: "f2", name: "meeting-recording.m4a", mime: "audio/mp4", size: 8_400_000, kind: "audio"),
                          fromUser: false, isPlaying: false, progress: 0, loading: false, onToggle: {}, onSeek: { _ in })
    }
    .padding()
}

/// Home with chats from every app (docs/continuity.md), from made-up data: each agent's row,
/// its latest chats as lines, All Chats; then search results.
struct LKHomeSample: View {
    var searching = false
    private static let now = Date().timeIntervalSince1970
    private static let palettes = LKAgentLook.assignPalettes(["default", "bruce", "carl"])

    private static func chat(_ id: String, _ title: String?, preview: String? = nil, label: String, ago minutes: Double,
                             current: Bool = false, active: Bool = false, match: String? = nil) -> ChatSessionInfo {
        ChatSessionInfo(session_id: id, title: title, preview: preview, source: label.lowercased(), source_label: label,
                        last_at: now - minutes * 60, messages: 12, current: current, active: active, match: match)
    }

    /// Off for a still picture (a scroll view doesn't render outside a window).
    var scrolls = true

    var body: some View {
        if scrolls {
            ScrollView { rows }.lkScreenBackground()
        } else {
            rows.frame(maxHeight: .infinity, alignment: .top).lkScreenBackground()
        }
    }

    private var rows: some View {
            VStack(alignment: .leading, spacing: LK.Spacing.sm) {
                if searching {
                    LKChatSearchRow(agentId: "bruce", palette: Self.palettes["bruce"], agentName: "Bruce",
                                    line: LKChatLine.Content(Self.chat("a", "Ramen in Cedar Park", label: "Desktop", ago: 50,
                                                                       match: "…the best ramen place is Ramen512…"),
                                                             highlighting: "ramen"))
                    LKChatSearchRow(agentId: "default", palette: Self.palettes["default"], agentName: "Default",
                                    line: LKChatLine.Content(Self.chat("b", "Budget", label: "Lekora", ago: 3_000,
                                                                       match: "ramen night is $40 a month"),
                                                             highlighting: "ramen"))
                } else {
                    LKAgentRow(.init(id: "default", palette: Self.palettes["default"], name: "Default",
                                     preview: "You: What's on my calendar tomorrow?", date: Date(), unread: true, working: nil))
                    LKAgentChatList(LKHomeChats.lines(
                        latest: Self.chat("d1", "Tickets refactor", preview: "Shall I open the pull request now, or wait for the tests?",
                                          label: "Desktop", ago: 2, active: true),
                        recent: [Self.chat("d0", "Calendar", label: "Lekora", ago: 5, current: true),
                                 Self.chat("d2", "Disk space on the Pi", label: "Terminal", ago: 200),
                                 Self.chat("d3", nil, preview: "Remind me about golf", label: "Telegram", ago: 2_000)]),
                        open: { _ in }, openAll: {})
                        .padding(.leading, LKAgentChatList.indent)
                    LKAgentRow(.init(id: "bruce", palette: Self.palettes["bruce"], name: "Bruce",
                                     preview: "", date: Date().addingTimeInterval(-3_600), unread: false,
                                     working: "Searching the web…"))
                    LKAgentChatList(LKHomeChats.lines(latest: Self.chat("b0", "Ramen", label: "Lekora", ago: 60, current: true),
                                                      recent: [Self.chat("b1", "Flights to Denver", label: "Desktop", ago: 1_500)]),
                                    open: { _ in }, openAll: {})
                        .padding(.leading, LKAgentChatList.indent)
                    LKAgentRow(.init(id: "carl", palette: Self.palettes["carl"], name: "Carl",
                                     preview: "No messages yet · Coding helper", date: nil, unread: false, working: nil))
                }
            }
            .padding(.horizontal, LK.Spacing.sm)
            .padding(.trailing, LK.Spacing.sm)
    }
}

#Preview("Home: chats everywhere") {
    LKHomeSample()
}

#Preview("Home: chats everywhere, dark, large text") {
    LKHomeSample()
        .preferredColorScheme(.dark)
        .dynamicTypeSize(.accessibility2)
}

#Preview("Home: search") {
    LKHomeSample(searching: true)
}
