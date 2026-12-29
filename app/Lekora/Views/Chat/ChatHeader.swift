import SwiftUI

// The top of a chat: who it is, what they run on, and the Auto-approve badge (docs/chat-screen.md).

/// The amber "Auto-approve" badge: the agent runs risky commands without asking.
struct LKAutoApproveBadge: View {
    var compact = false

    var body: some View {
        // An HStack, not a Label: in the navigation bar a Label shrinks to its icon.
        HStack(spacing: 3) {
            Image(systemName: "bolt.shield.fill")
            Text(compact ? "Auto" : "Auto-approve")
        }
        .font(.caption2.weight(.semibold))
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(LK.Palette.warning.opacity(0.18), in: Capsule())
        .foregroundStyle(LK.Palette.warning)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Auto-approve is on: risky commands run without asking")
    }
}

/// What the top of a chat says under the name, most important first (docs/chat-screen.md).
struct ChatHeaderDetail: Equatable {
    /// The agent runs risky commands without asking: the amber badge.
    var auto = false
    /// What's happening while not connected ("Offline"): then neither the instance nor the model.
    var connection: String?
    /// The instance's name, once there are several.
    var computer: String?
    var model: String?
    /// With several chats: which one this is. It takes the model's place (the model is in the "…" menu).
    var chat: String?

    init(auto: Bool = false, connection: String? = nil, computer: String? = nil, model: String? = nil,
         chat: String? = nil) {
        self.auto = auto
        self.connection = connection
        self.computer = connection == nil ? computer : nil
        self.chat = connection == nil ? chat : nil
        self.model = connection == nil && chat == nil ? Self.short(model) : nil
    }

    /// What follows the badge and the instance: the chat, else the model.
    var last: String? { chat ?? model }

    /// "anthropic/claude-sonnet-5.5" is "claude-sonnet-5.5".
    static func short(_ model: String?) -> String? { model?.components(separatedBy: "/").last }

    /// Everything on one line.
    var whole: String? {
        let words = [connection, computer, last].compactMap { $0 }
        return words.isEmpty ? nil : words.joined(separator: " · ")
    }

    /// What stays when there's little room: the model goes first (it's in the "…" menu).
    var needed: String? { connection ?? computer }

    /// A name on two lines, broken between words so the longer line is as short as can be;
    /// nil when it's one word.
    static func twoLines(_ name: String, width: (String) -> CGFloat) -> [String]? {
        let words = name.split(separator: " ").map(String.init)
        guard words.count > 1 else { return nil }
        let splits = (1..<words.count).map { [words[..<$0].joined(separator: " "), words[$0...].joined(separator: " ")] }
        return splits.min { a, b in (a.map(width).max() ?? 0) < (b.map(width).max() ?? 0) }
    }
}

/// The agent at the top of a chat: avatar, name, and what matters under it. Its own view
/// so the navigation bar redraws it whenever the chat's settings change.
///
/// The bar leaves it little room, so it takes the first way that fits, by its real width: the name
/// is always whole, the model gives way before the Auto badge and the connection do.
struct ChatHeaderTitle: View {
    @ObservedObject var gateway: GatewayClient
    let profileName: String
    /// The computer it's on, once there are several.
    let computer: String?
    /// What's happening while not connected; nil = connected (shows the model).
    let connection: String?
    let working: Bool
    /// Other agents with unread replies: a small count before the agent, next to the back button.
    var unread = 0

    private var detail: ChatHeaderDetail {
        let key = gateway.activeProfileId
        let settings = gateway.chatSettings[key]
        let several = gateway.hasMultipleChats && !GroupData.isKey(key)
            && (ChatKey(key).isExtra || gateway.chatKeys(of: key).count > 1)
        return ChatHeaderDetail(auto: settings?.runsWithoutAsking == true, connection: connection,
                                computer: computer, model: settings?.model?.model,
                                chat: several ? gateway.chatName(key) : nil)
    }

    var body: some View {
        let detail = self.detail
        HStack(spacing: unread > 0 ? 6 : LK.Spacing.sm) {
            if let group = gateway.group(for: gateway.activeProfileId) {
                LKGroupAvatar(members: group.members, palettes: gateway.avatarPalettes, size: unread > 0 ? 26 : 30, working: working)
            } else {
                LKAgentAvatar(id: gateway.activeAgentId, palette: gateway.avatarPalettes[gateway.activeAgentId],
                              size: unread > 0 ? 24 : 28, working: working)
            }
            ChatHeaderNames(name: profileName, detail: detail)
        }
        // All the room there is, from the left: it stays put whatever the name.
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([profileName, detail.auto ? "Auto-approve is on" : nil, detail.whole]
            .compactMap { $0 }.joined(separator: ", "))
        .accessibilityShowsLargeContentViewer {
            Text([profileName, detail.whole].compactMap { $0 }.joined(separator: "\n"))
        }
    }
}

/// The name and the line under it, in the first arrangement that fits.
struct ChatHeaderNames: View {
    let name: String
    let detail: ChatHeaderDetail
    /// Less than this of the model's name says nothing: then it's left out.
    @ScaledMetric(relativeTo: .caption) private var modelWidth: CGFloat = 70

    private static func width(_ text: String) -> CGFloat {
        #if canImport(UIKit)
        return (text as NSString).size(withAttributes: [.font: UIFont.preferredFont(forTextStyle: .subheadline)]).width
        #else
        return CGFloat(text.count)
        #endif
    }

    /// Something has to stay under the name.
    private var hasNeeded: Bool { detail.auto || detail.needed != nil }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            arranged([name], .headline) { whole }
            arranged([name], .headline) { short }
            arranged([name], .headline) { tight }
            if let two = ChatHeaderDetail.twoLines(name, width: Self.width) {
                if hasNeeded {
                    arranged(two, .footnote.weight(.semibold), spacing: -2) { needed }
                    arranged(two, .footnote.weight(.semibold), spacing: -2) { tight }
                    arranged(two, .caption.weight(.semibold), spacing: -2) { tight }
                } else {
                    arranged(two, .subheadline.weight(.semibold), spacing: -2) { EmptyView() }
                    arranged(two, .footnote.weight(.semibold), spacing: -1) { EmptyView() }
                    arranged(two, .caption.weight(.semibold), spacing: -1) { EmptyView() }
                }
            } else {
                arranged([name], .subheadline.weight(.semibold)) { short }
                arranged([name], .subheadline.weight(.semibold)) { tight }
                arranged([name], .footnote.weight(.semibold)) { tight }
            }
            // Large text and no room for it: the normal size, so the name stays whole.
            Group {
                if let two = ChatHeaderDetail.twoLines(name, width: Self.width) {
                    arranged(two, .caption.weight(.semibold), spacing: -2) { tight }
                } else {
                    arranged([name], .caption.weight(.semibold)) { tight }
                    arranged([name], .caption2.weight(.semibold)) { tight }
                }
            }
            .dynamicTypeSize(...DynamicTypeSize.large)
            // Very long words: smaller, on two lines.
            VStack(alignment: .leading, spacing: 0) {
                Text(name).font(.footnote.weight(.semibold)).lineLimit(2).minimumScaleFactor(0.6)
                tight
            }
            .dynamicTypeSize(...DynamicTypeSize.large)
        }
    }

    private func arranged<Under: View>(_ lines: [String], _ font: Font, spacing: CGFloat = 0,
                                       @ViewBuilder under: () -> Under) -> some View {
        VStack(alignment: .leading, spacing: spacing) {
            ForEach(lines, id: \.self) { Text($0).font(font).foregroundStyle(.primary).fixedSize() }
            under()
        }
        .lineLimit(1)
    }

    private func words(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).lineLimit(1)
    }

    /// The badge and everything else, whole.
    @ViewBuilder private var whole: some View {
        if detail.auto || detail.whole != nil {
            HStack(spacing: 4) {
                if detail.auto { LKAutoApproveBadge(compact: true) }
                if let text = detail.whole { words(text).fixedSize() }
            }
        }
    }

    /// With the badge or the instance's name: just those. Without them: as much of the model as fits.
    @ViewBuilder private var short: some View {
        if hasNeeded {
            needed
        } else if let model = detail.last {
            words(model).frame(idealWidth: modelWidth, alignment: .leading)
        }
    }

    /// The least room: the badge as its amber symbol, with "Auto" when nothing else is there.
    @ViewBuilder private var tight: some View {
        if hasNeeded {
            HStack(spacing: 3) {
                if detail.auto {
                    Image(systemName: "bolt.shield.fill").foregroundStyle(LK.Palette.warning)
                    if detail.needed == nil { Text("Auto").foregroundStyle(LK.Palette.warning).fixedSize() }
                }
                if let connection = detail.connection {
                    Text(connection).foregroundStyle(.secondary).fixedSize()
                } else if let computer = detail.computer {
                    Text(computer).foregroundStyle(.secondary).frame(idealWidth: 36, alignment: .leading)
                }
            }
            .font(.caption2.weight(.semibold))
            .lineLimit(1)
        }
    }

    @ViewBuilder private var needed: some View {
        if hasNeeded {
            HStack(spacing: 4) {
                if detail.auto { LKAutoApproveBadge(compact: true) }
                if let connection = detail.connection {
                    words(connection).fixedSize()
                } else if let computer = detail.computer {
                    words(computer).frame(idealWidth: 40, alignment: .leading)
                }
            }
        }
    }
}

/// The top of a chat that's in a project (docs/projects.md): the agent's name, and under it "🛠 Garden Shed ›",
/// which opens the project. The avatar and name still open Chat Settings. The model makes room (it's in the "…"
/// menu); Auto-approve stays in sight beside the name.
struct ChatHeaderProject: View {
    @ObservedObject var gateway: GatewayClient
    let profileName: String
    let project: ProjectSummary
    /// The computer it's on, once there are several.
    let computer: String?
    let working: Bool
    var unread = 0
    let settings: () -> Void
    let open: () -> Void

    private var auto: Bool { gateway.chatSettings[gateway.activeProfileId]?.runsWithoutAsking == true }

    /// The bar leaves little room beside its three buttons: the avatar goes before the project's
    /// name is cut short. The computer's name sits beside the project's, or under it when there's no room.
    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(avatar: true)
            row(avatar: false)
            row(avatar: false, emoji: false)
            // Three lines, or large text with no room for it: the normal size, so it stays in the bar.
            Group {
                if computer != nil { row(avatar: false, below: true) }
                row(avatar: false, emoji: false, below: computer != nil, scale: 0.8)  // still too long: smaller, then cut
            }
            .dynamicTypeSize(...DynamicTypeSize.large)
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    }

    private func row(avatar: Bool, emoji: Bool = true, below: Bool = false, scale: CGFloat = 1) -> some View {
        HStack(spacing: unread > 0 ? 6 : LK.Spacing.sm) {
            if avatar {
                Button(action: settings) {
                    LKAgentAvatar(id: gateway.activeAgentId, palette: gateway.avatarPalettes[gateway.activeAgentId],
                                  size: unread > 0 ? 24 : 28, working: working)
                }
                .buttonStyle(.plain)
                .accessibilityHidden(true)  // the name says and does the same
            }
            VStack(alignment: .leading, spacing: 0) {
                Button(action: settings) {
                    HStack(spacing: 3) {
                        ViewThatFits(in: .horizontal) {
                            if !below { Text(profileName).font(.headline).fixedSize() }  // three lines: no room
                            Text(profileName).font(.subheadline.weight(.semibold)).fixedSize()
                            Text(profileName).font(.footnote.weight(.semibold)).minimumScaleFactor(0.7)
                        }
                        .lineLimit(1)
                        if auto {
                            Image(systemName: "bolt.shield.fill").font(.caption2).foregroundStyle(LK.Palette.warning)
                        }
                    }
                    .foregroundStyle(.primary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel([profileName, computer.map { "on " + $0 }, auto ? "Auto-approve is on" : nil]
                    .compactMap { $0 }.joined(separator: ", "))
                .accessibilityHint("Opens chat settings")
                Button(action: open) {
                    HStack(spacing: 3) {
                        Text(emoji ? project.icon + " " + project.name : project.name)
                            .lineLimit(1)
                            .minimumScaleFactor(scale)
                        Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold))
                        if let computer, !below {
                            Text("· " + computer).lineLimit(1)
                        }
                    }
                    .font(below ? .caption2 : .caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, below ? 0 : 4)
                    .contentShape(Rectangle())
                    .padding(.bottom, below ? 0 : -4)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Project: " + project.name)
                .accessibilityHint("Opens the project")
                if let computer, below {
                    Text(computer).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        .accessibilityHidden(true)  // said with the agent's name
                }
            }
        }
    }
}

// MARK: - Voice replies

extension AgentVoiceSettings {
    var repliesOn: Bool { speak != "off" }
    var isPersonality: Bool { style == "personality" }

    /// Voice replies off (nil), or on in this style (tts | personality): the way they were last on.
    func replying(in style: String?, lastOn: String? = nil) -> AgentVoiceSettings {
        var changed = self
        changed.speak = style == nil ? "off" : (speak == "off" ? lastOn ?? "always" : speak)
        if let style { changed.style = style }
        return changed
    }

    /// Another style; voice replies stay on or off as they are.
    func styled(_ style: String) -> AgentVoiceSettings {
        var changed = self
        changed.style = style
        return changed
    }
}

/// Voice replies, one tap away (docs/voice.md §2). Tap: on or off. Hold: off, plain voice or personality voice.
struct ChatVoiceButton: View {
    let settings: AgentVoiceSettings
    /// Connected, and the instance has said how this agent's voice is set.
    let ready: Bool
    /// Without a Hermes voice there's only the iPhone's: no personality to choose.
    let hasHermesVoice: Bool
    /// nil = off; else on, in this style.
    let choose: (String?) -> Void
    /// What being on means. A private chat reads replies aloud instead.
    var hint = "Replies come as voice notes"

    private var on: Bool { settings.repliesOn }

    var body: some View {
        Menu {
            Button("Voice Replies Off", systemImage: on ? "speaker.slash" : "checkmark") { choose(nil) }
            Button("Plain Voice", systemImage: on && !settings.isPersonality ? "checkmark" : "speaker.wave.2") { choose("tts") }
            if hasHermesVoice {
                Button("Personality Voice", systemImage: on && settings.isPersonality ? "checkmark" : "theatermasks") {
                    choose("personality")
                }
            }
        } label: {
            // The same size on and off, so nothing beside it moves.
            ZStack {
                if on {
                    Circle().fill(settings.isPersonality ? LKVoiceBubble.personalityColor : LK.Palette.accent)
                    Image(systemName: "speaker.wave.2.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(settings.isPersonality ? .white : LK.Palette.onAccent)
                } else {
                    Image(systemName: "speaker.slash")
                }
            }
            .frame(width: 28, height: 28)
            .opacity(ready || !on ? 1 : 0.4)
        } primaryAction: {
            choose(on ? nil : settings.style)
        }
        .sensoryFeedback(.selection, trigger: on)
        .disabled(!ready)
        .accessibilityLabel(on ? "Voice replies on" : "Voice replies off")
        .accessibilityValue([settings.speak == "voice_notes" ? "To my voice notes" : nil,
                             on && settings.isPersonality ? "Personality Voice" : nil].compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint(hint)
    }
}

// MARK: - The "…" menu

/// Everything else about the chat: model, voice style, new chat, past chats and Chat Settings.
struct ChatMoreMenu: View {
    @ObservedObject var gateway: GatewayClient
    let connected: Bool
    /// A new chat is being started: not twice.
    let startingNewChat: Bool
    let chooseModel: () -> Void
    let chooseStyle: (String) -> Void
    let newChat: () -> Void
    let pastChats: () -> Void
    let settings: () -> Void

    private var profileId: String { gateway.activeProfileId }
    private var voice: AgentVoiceSettings { gateway.voiceSettings[profileId] ?? .standard }

    var body: some View {
        // The agent's other chats with something new: a dot here, so it's seen from anywhere in a long chat.
        let news = gateway.otherChatsWithNews(than: profileId)
        Menu {
            Button(action: chooseModel) {
                Text("Model")
                if let model = ChatHeaderDetail.short(gateway.chatSettings[profileId]?.model?.model) { Text(model) }
                Image(systemName: "cpu")
            }
            .disabled(!connected || gateway.isNotMadeYet(profileId))  // chosen once the chat has begun
            // Without a Hermes voice there's only the iPhone's: no style to choose (as in Chat Settings).
            if gateway.hermesVoice[profileId]?.available != false {
                Section("Voice Style") {
                    style("Plain Voice", "tts", "speaker.wave.2")
                    style("Personality Voice", "personality", "theatermasks")
                }
            }
            Section {
                Button("New Chat", systemImage: "square.and.pencil", action: newChat).disabled(!connected || startingNewChat)
                Button(action: pastChats) {
                    Text("All Chats")
                    if news > 0 { Text(news == 1 ? "New in another chat" : "New in \(news) chats") }
                    Image(systemName: "clock.arrow.circlepath")
                }
                .disabled(!connected)
            }
            Section {
                Button("Chat Settings", systemImage: "gearshape", action: settings)
            }
        } label: {
            Image(systemName: "ellipsis")
                .overlay(alignment: .topTrailing) {
                    if news > 0 {
                        Circle().fill(LK.Palette.accent).frame(width: 8, height: 8).offset(x: 4, y: -7)
                    }
                }
        }
        .menuOrder(.fixed)
        .accessibilityLabel("More")
        .accessibilityValue(news > 0 ? "New messages in another chat" : "")
    }

    /// A tick on the current one. Choosing the current one again changes nothing.
    private func style(_ title: String, _ value: String, _ symbol: String) -> some View {
        let current = (voice.isPersonality ? "personality" : "tts") == value
        return Toggle(title, systemImage: symbol, isOn: Binding(get: { current }, set: { _ in
            if !current { chooseStyle(value) }
        }))
        .disabled(!connected || gateway.voiceSettings[profileId] == nil)
    }
}
