import SwiftUI

/// Chat Settings (docs/chat-settings.md): who you're talking to, where to go from here, the model and how
/// full the chat is, what applies to this chat, what applies to every chat with the agent, voice, and ways to
/// fix a chat. Opened by tapping the agent at the top of a chat. Changes go to Hermes as its own commands.
struct ChatSettingsView: View {
    @ObservedObject var gateway: GatewayClient
    let profileId: String
    let agentName: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var page: Page?
    @State private var toast: LKToast?
    /// The action on its way to Hermes ("new", "retry", …): the others wait.
    @State private var busy: String?
    @State private var confirmingYolo = false
    @State private var confirmingApprovalsOff = false
    @State private var confirmingUndo = false
    @State private var pendingRename: ChatSessionInfo?
    /// The model list (docs/model-picker.md).
    @State private var choosingModel = false
    /// The backup models (docs/backup-models.md), and Hermes not saying them. Neither: not asked yet,
    /// or a plugin from before them, and there's no row.
    @State private var backups: BackupModelsData?
    @State private var backupsFailed = false
    /// Hermes was asked: a value still missing is unknown, not on its way.
    @State private var askedSettings = false
    @State private var askedVoice = false
    /// Direct Voice's service, when Lekora talks to one itself (docs/voice.md §4).
    /// The service Direct Voice really uses ("auto" for Hermes' own voice); nil until it has said.
    @State private var directSource: String?
    @State private var askedDirect = false
    @State private var confirmingStop = false

    private enum Page: String, Identifiable {
        case pastChats, artifacts, cronJobs, tools, directVoice, iphoneVoice, voiceOptions, backups
        var id: String { rawValue }
    }

    private var isConnected: Bool {
        if case .connected = gateway.state { return true }
        return false
    }

    /// Whose chat this is (docs/multiple-chats.md).
    private var agentId: String { ChatKey.agent(of: profileId) }
    /// A new chat before its first message: it can't be asked about yet, so only what's the agent's shows.
    private var isNewChat: Bool { gateway.isNotMadeYet(profileId) }
    private var settingsKey: String { isNewChat ? agentId : profileId }

    private var settings: ChatSettingsData? {
        let held = gateway.chatSettings[settingsKey]
        // What's set in the main chat (its name, its Auto-Approve) isn't the new one's.
        return isNewChat ? held?.agentsOnly : held
    }

    var body: some View {
        NavigationStack {
            LKPage {
                header
                if !isConnected {
                    LKNotice(.info, "Not connected to \(gateway.savedHost?.instanceName ?? "your Hermes instance"). You can change things here once Lekora can reach it.")
                } else if settings == nil, askedSettings {
                    LKNotice(.warning, "Hermes didn't say how this chat is set up. Pull down to try again.")
                } else if isNewChat {
                    LKNotice(.info, "This is a new chat. Its model and other settings can be changed once you've sent a message.")
                }
                quickButtons
                if !isNewChat {
                    modelCard
                    thisChat
                }
                wholeAgent
                voiceSection
                if !isNewChat { fixThisChat }
            }
            .navigationTitle("Chat Settings")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .navigationDestination(item: $page) { destination($0) }
            .lkToast($toast)
            .task(id: isConnected) { await load() }
            .refreshable { await load() }
            .onChange(of: page) { _, now in
                if now == nil { Task { await loadDirectVoice() } }  // perhaps chosen there
            }
            .sheet(isPresented: $choosingModel, onDismiss: {
                // Hermes switches a moment after the choice: then show the new model here.
                Task {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    await gateway.loadSettings(for: profileId)
                }
            }) {
                ModelButtonSheet(gateway: gateway, profileId: profileId, agentName: agentName)
            }
            .alert("Turn on auto-approve?", isPresented: $confirmingYolo) {
                Button("Turn On", role: .destructive) { change("yolo", .flag(true)) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("\(agentName) will run risky commands in this chat without asking you first, such as deleting files or running scripts. You can turn it off any time.")
            }
            .alert("Never ask for approval?", isPresented: $confirmingApprovalsOff) {
                Button("Never Ask", role: .destructive) { change("approvals", .text("off")) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("\(agentName) will run risky commands without asking, in every chat with it.")
            }
            .alert("Undo the last turn?", isPresented: $confirmingUndo) {
                Button("Undo", role: .destructive) { act("undo") }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Removes your last message and \(agentName)'s reply from what it remembers.")
            }
            .alert("\(agentName) is still working", isPresented: $confirmingStop) {
                Button("Stop and Start New", role: .destructive) { act("new", stoppingWork: true) }
                Button("Keep Working", role: .cancel) {}
            } message: {
                Text("A new chat stops what it's doing. This chat stays in All Chats.")
            }
            .renamingChats($pendingRename, gateway: { _ in gateway }, profileId: profileId, rename: rename)
        }
        .tint(LK.Palette.accent)
    }

    @ViewBuilder
    private func destination(_ page: Page) -> some View {
        switch page {
        case .pastChats:
            // Straight to the chat, which is under these settings.
            PastChatsView(gateway: gateway, profileId: agentId, agentName: agentName,
                          openCurrent: { dismiss() }, continued: { dismiss() }, showLive: { dismiss() })
        case .artifacts: ArtifactsListView(gateway: gateway, profileId: profileId, agentName: agentName)
        case .cronJobs: SchedulesView(gateway: gateway, profileId: agentId)
        case .tools: AgentToolsView(gateway: gateway, profileId: agentId, agentName: agentName)
        case .backups:
            BackupModelsView(gateway: gateway, profileId: agentId, agentName: agentName, known: backups) {
                backups = $0
                backupsFailed = false
            }
        case .directVoice: DirectVoiceView(gateway: gateway, profileId: agentId, agentName: agentName)
        case .iphoneVoice:
            LKVoicePicker(selected: voice.voice, rate: voice.rate, toast: $toast) { picked in
                var updated = voice
                updated.voice = picked
                do { try await gateway.setVoiceSettings(updated, for: profileId) } catch {
                    say(ChatSettingsWords.couldNotChange(error))
                    throw error  // the tick goes back too
                }
            }
        case .voiceOptions: VoiceOptionsView(gateway: gateway, profileId: agentId, agentName: agentName)
        }
    }

    // MARK: - The top

    private var header: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: LK.Spacing.sm))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 14))
        return layout {
            LKAgentAvatar(id: agentId, palette: gateway.avatarPalettes[agentId], size: 64)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(agentName).font(.title.weight(.bold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Button {
                    pendingRename = ChatSessionInfo(session_id: gateway.currentChat[profileId] ?? "", title: settings?.title, current: true)
                } label: {
                    HStack(spacing: 6) {
                        Text(chatName).multilineTextAlignment(.leading)
                        Image(systemName: "pencil").imageScale(.small).foregroundStyle(LK.Palette.accent)
                    }
                    .font(LK.Typography.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 13)  // at least 44 to tap, without pushing the rest apart
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, -13)
                .disabled(!isConnected || settings == nil || isNewChat)
                .accessibilityLabel("Chat name, \(chatName)")
                .accessibilityHint("Renames it")
                if settings?.runsWithoutAsking == true { LKAutoApproveBadge().padding(.top, 4) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, LK.Spacing.xs)
    }

    private var chatName: String {
        if isNewChat { return "New chat" }
        guard let settings else { return askedSettings || !isConnected ? "Chat name unknown" : "…" }
        return settings.title.flatMap { $0.isEmpty ? nil : $0 } ?? (isNewChat ? "New chat" : "Untitled chat")
    }

    private var quickButtons: some View {
        LKStatGrid(columns: 4) {
            quick("New Chat", "square.and.pencil", LK.Palette.accent, working: busy == "new") { act("new") }
                .disabled(!isConnected || busy != nil)
            // Earlier conversations: read one, or continue it (docs/chats.md).
            quick("All Chats", "clock.arrow.circlepath", KanbanBoard.ocean) { page = .pastChats }
            // Everything this agent made for you (docs/artifacts.md).
            quick("Artifacts", "square.on.square", KanbanBoard.plum) { page = .artifacts }
            // What this agent does on its own (docs/scheduler.md).
            quick("Cron Jobs", "calendar.badge.clock", LK.Palette.warm) { page = .cronJobs }
        }
    }

    private func quick(_ title: String, _ symbol: String, _ tint: Color, working: Bool = false,
                       action: @escaping () -> Void) -> some View {
        Button(action: action) { ChatQuickLabel(title: title, symbol: symbol, tint: tint, working: working) }
            .buttonStyle(.lkPressable)
    }

    // MARK: - The model, and how full the chat is

    private var modelCard: some View {
        let full = ChatSettingsWords.fullness(settings?.usage)
        let top = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: LK.Spacing.xs))
            : AnyLayout(HStackLayout(alignment: .center, spacing: LK.Spacing.md))
        return VStack(alignment: .leading, spacing: 14) {
            top {
                VStack(alignment: .leading, spacing: 2) {
                    Text(ChatSettingsWords.modelScope(settings?.model))
                        .font(LK.Typography.subheadline).foregroundStyle(.secondary)
                    Text(ChatSettingsWords.modelName(settings?.model) ?? (settings == nil ? waiting(askedSettings) : "—"))
                        .font(.title3.weight(.semibold))
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                        .minimumScaleFactor(0.8)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                // Straight to Hermes' own model list, over these settings; nothing in the chat.
                LKPillButton("Change") { choosingModel = true }
                    .disabled(!isConnected)
                    .accessibilityLabel("Change Model")
            }
            if !GroupData.isKey(profileId), backups != nil || backupsFailed {
                Divider()
                BackupsRow(backups: backups) { page = .backups }
                    .disabled(!isConnected)
                Divider()
            }
            VStack(alignment: .leading, spacing: 7) {
                if let full { ChatFullBar(share: full) }
                LKHeadRow {
                    Text(ChatSettingsWords.full(full))
                } button: {
                    Text(ChatSettingsWords.cost(settings?.usage)).monospacedDigit()
                }
                .font(LK.Typography.footnote)
                .foregroundStyle(.secondary)
            }
        }
        .lkSoftCard(padding: 16)
    }

    // MARK: - This chat

    @ViewBuilder
    private var thisChat: some View {
        LKSectionTitle("This Chat")
        ChatRowsCard {
            if let effort = settings?.reasoning?.effort {
                LKMenuRow("Reasoning", "brain", words: ChatSettingsWords.reasoningNote, value: ChatSettingsWords.reasoning(effort)) {
                    choices("Reasoning", ChatSettingsWords.reasoningChoices(current: effort), current: effort) {
                        change("reasoning", .text($0))
                    }
                }
            } else {
                unknown("Reasoning", "brain", askedSettings)
            }
            if let fast = settings?.fast {
                LKToggleRow("Fast Mode", "hare", words: ChatSettingsWords.fastNote,
                            isOn: Binding(get: { fast != "normal" },
                                          set: { change("fast", .text($0 ? "fast" : "normal")) }))
            } else {
                unknown("Fast Mode", "hare", askedSettings)
            }
            if let yolo = settings?.yolo {
                LKToggleRow("Auto-Approve", "bolt.shield", words: "Runs risky commands without asking",
                            tint: yolo ? LK.Palette.warning : LK.Palette.accent,
                            isOn: Binding(get: { yolo }, set: { on in
                                if on { confirmingYolo = true } else { change("yolo", .flag(false)) }
                            }))
            } else {
                unknown("Auto-Approve", "bolt.shield", askedSettings)
            }
            // How many of Hermes' own notices this chat shows (docs/status-updates.md).
            LKMenuRow("Status Updates", "bell", value: ChatSettingsWords.statusUpdates(gateway.statusUpdates(for: profileId))) {
                choices("Status Updates", ChatSettingsWords.statusUpdatesChoices, current: gateway.statusUpdates(for: profileId)) { value in
                    Task { if let problem = await gateway.saveStatusUpdates(value, for: profileId) { say(problem) } }
                }
            }
        }
        .disabled(!isConnected)
        LKSectionNote(ChatSettingsWords.statusUpdatesNote(gateway.statusUpdates(for: profileId))
                      + "\nReasoning and Fast Mode go back to the default when Hermes restarts.")
    }

    // MARK: - Every chat with the agent

    @ViewBuilder
    private var wholeAgent: some View {
        LKSectionTitle("All of \(agentName)'s Chats")
        ChatRowsCard {
            if let personality = settings?.personality {
                LKMenuRow("Personality", "theatermasks", value: ChatSettingsWords.personality(personality.current)) {
                    choices("Personality", ChatSettingsWords.personalityChoices(personality), current: personality.current) {
                        change("personality", .text($0))
                    }
                }
                .disabled(!isConnected)
            } else {
                unknown("Personality", "theatermasks", askedSettings)
            }
            if let approvals = settings?.approvals {
                LKMenuRow("Approvals", "hand.raised", value: ChatSettingsWords.approvals(approvals),
                          tint: approvals == "off" ? LK.Palette.warning : nil) {
                    choices("Approvals", ChatSettingsWords.approvalModes, current: approvals) { mode in
                        if mode == "off" { confirmingApprovalsOff = true } else { change("approvals", .text(mode)) }
                    }
                }
                .disabled(!isConnected)
            } else {
                unknown("Approvals", "hand.raised", askedSettings)
            }
            if let show = settings?.show_reasoning {
                LKToggleRow("Show Reasoning", "text.bubble",
                            isOn: Binding(get: { show }, set: { change("show_reasoning", .flag($0)) }))
                    .disabled(!isConnected)
            } else {
                unknown("Show Reasoning", "text.bubble", askedSettings)
            }
            // The page says itself when it can't reach Hermes.
            LKFactRow("Tools", "wrench.and.screwdriver", value: "Choose") { page = .tools }
        }
        LKSectionNote("Saved for \(agentName) only. Tools are for its Lekora chats.")
    }

    // MARK: - Voice (docs/voice.md §2)

    private var voice: AgentVoiceSettings { gateway.voiceSettings[profileId] ?? .standard }
    private var hermesVoice: HermesVoiceInfo? { gateway.hermesVoice[profileId] }

    /// Whose voice it is; nil until the instance has said.
    private var heard: ChatSettingsWords.Heard? {
        guard gateway.voiceSettings[profileId] != nil, let hermesVoice else { return nil }
        return .init(hermes: hermesVoice, direct: directSource, settings: voice, iphoneVoice: LKVoiceNames.name(of: voice.voice))
    }

    @ViewBuilder
    private var voiceSection: some View {
        LKSectionTitle("Voice")
        ChatRowsCard {
            if let heard {
                LKMenuRow("Voice Replies", "waveform", value: ChatSettingsWords.voiceReplies(voice.speak)) {
                    choices("Voice Replies", ChatSettingsWords.voiceReplyModes, current: voice.speak) { value in
                        changeVoice { $0.speak = value }
                    }
                }
                LKFactRow("Voice", "person.wave.2", value: heard.name ?? waiting(askedDirect)) {
                    page = heard.isHermes ? .directVoice : .iphoneVoice
                }
            } else {
                unknown("Voice Replies", "waveform", askedVoice)
                unknown("Voice", "person.wave.2", askedVoice)
            }
            LKFactRow("More Voice Options", "slider.horizontal.3", value: "") { page = .voiceOptions }
        }
        .disabled(!isConnected)
        if let heard { LKSectionNote(heard.note(agentName: agentName)) }
    }

    // MARK: - Fix this chat

    @ViewBuilder
    private var fixThisChat: some View {
        LKSectionTitle("Fix This Chat")
        ChatRowsCard {
            fix("retry", "Retry Last Message", "arrow.clockwise", "Asks for a new answer") { act("retry") }
            fix("undo", "Undo Last Turn", "arrow.uturn.backward",
                "\(agentName) forgets your last message and its reply") { confirmingUndo = true }
            fix("compress", "Compress", "arrow.down.right.and.arrow.up.left",
                "Makes room by shortening older messages") { act("compress") }
        }
        .disabled(!isConnected || busy != nil)
    }

    private func fix(_ id: String, _ title: String, _ symbol: String, _ words: String,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) { ChatSettingLabel(title: title, symbol: symbol, words: words, working: busy == id) }
            .buttonStyle(.plain)
    }

    // MARK: - Pieces

    private func waiting(_ asked: Bool) -> String { asked || !isConnected ? "Unknown" : "…" }

    /// A setting Hermes hasn't said yet, or can't.
    private func unknown(_ title: String, _ symbol: String, _ asked: Bool) -> some View {
        ChatSettingLabel(title: title, symbol: symbol, words: waiting(asked))
            .opacity(0.6)
            .accessibilityElement(children: .combine)
    }

    /// A menu's choices with a tick at the current one.
    private func choices(_ title: String, _ options: [ChatSettingsWords.Choice], current: String,
                         pick: @escaping (String) -> Void) -> some View {
        Picker(title, selection: Binding(get: { current }, set: { if $0 != current { pick($0) } })) {
            ForEach(options) { Text($0.title).tag($0.value) }
        }
        .pickerStyle(.inline)
        .labelsHidden()
    }

    // MARK: - Loading and changing

    private func load() async {
        guard isConnected else { return }
        async let chat: Void = loadChat()
        async let voice: Void = loadVoice()
        async let fallbacks: Void = loadBackups()
        _ = await (chat, voice, fallbacks)
    }

    private func loadBackups() async {
        guard !GroupData.isKey(profileId) else { return }
        do {
            backups = try await gateway.backupModels(for: profileId)
            backupsFailed = false
        } catch {
            guard !Task.isCancelled else { return }
            let lacksThem = BackupModelsWords.pluginLacksThem(error)
            if lacksThem { backups = nil }
            backupsFailed = !lacksThem
        }
    }

    private func loadChat() async {
        await gateway.loadSettings(for: settingsKey)
        if !Task.isCancelled { askedSettings = true }
    }

    private func loadVoice() async {
        await gateway.loadVoiceSettings(for: profileId)
        if !Task.isCancelled { askedVoice = true }
        await loadDirectVoice()
    }

    private func loadDirectVoice() async {
        guard isConnected, hermesVoice?.available == true else { return }
        let info = try? await gateway.directVoice(for: profileId)
        if !Task.isCancelled { askedDirect = true }
        guard let info else { return }
        directSource = ChatSettingsWords.directSource(info)
    }

    private func say(_ text: String) { toast = LKToast(text: text) }

    private func rename(_ chat: ChatSessionInfo, to name: String) async throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name != settings?.title else { return }
        if !chat.session_id.isEmpty {
            do {
                try await gateway.renameChat(chat.session_id, to: name, in: profileId)
                return
            } catch let error as HostError where ["UNKNOWN_CHAT", "UNAVAILABLE", "INVALID_MESSAGE"].contains(error.code) {
                // A chat Hermes hasn't saved yet, or an older plugin: Hermes' own /title does it.
            }
        }
        try await gateway.changeSetting("title", to: .text(name), in: profileId)
    }

    private func change(_ key: String, _ value: SettingValue) {
        Task {
            do { try await gateway.changeSetting(key, to: value, in: settingsKey) }
            catch { say(ChatSettingsWords.couldNotChange(error)) }
        }
    }

    private func changeVoice(_ edit: (inout AgentVoiceSettings) -> Void) {
        var updated = voice
        edit(&updated)
        Task {
            do { try await gateway.setVoiceSettings(updated, for: profileId) }
            catch { say(ChatSettingsWords.couldNotChange(error)) }
        }
    }

    private func act(_ action: String, stoppingWork: Bool = false) {
        guard busy == nil else { return }
        // Beside the others, at once: nothing stops (docs/multiple-chats.md).
        if action == "new", gateway.newChat(with: agentId) != nil { return dismiss() }
        busy = action
        Task {
            defer { busy = nil }
            do {
                switch action {
                case "new": try await gateway.startNewChat(in: profileId, stoppingWork: stoppingWork)
                case "undo": try await gateway.undoLastTurn(in: profileId)
                default: try await gateway.runChatAction(action, in: profileId)
                }
                // Hermes answers in the chat. Not under something opened meanwhile.
                if page == nil, !choosingModel { dismiss() }
            } catch is NewChatWouldStopWork {
                confirmingStop = true
            } catch {
                say("Couldn't do that: \(error.localizedDescription)")
            }
        }
    }
}

// MARK: - Pieces

/// The page's rows. At the very largest text they stop growing, so "Personality" and "Reasoning" stay whole
/// between the icon and the switch.
private struct ChatRowsCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        LKRowsCard { content }
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }
}

/// One of the big buttons: a symbol in its colour and two short words.
private struct ChatQuickLabel: View {
    let title: String
    let symbol: String
    let tint: Color
    let working: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(spacing: LK.Spacing.sm) {
            Group {
                if working {
                    ProgressView()
                } else {
                    Image(systemName: symbol).font(.title3.weight(.semibold)).foregroundStyle(tint)
                        .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // stays inside its circle
                }
            }
            .frame(width: 46, height: 46)
            .background(tint.opacity(0.16), in: Circle())
            Text(title).font(LK.Typography.captionStrong)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                // One line, words whole; four in a row have less room than two (LKStatGrid).
                .dynamicTypeSize(...(typeSize >= .xxxLarge ? DynamicTypeSize.accessibility2 : .xLarge))
                .padding(.horizontal, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(LK.Canvas.card, in: RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous))
        .contentShape(Rectangle())
        .opacity(isEnabled || working ? 1 : 0.45)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(working ? "Starting" : "")
    }
}

/// A row that says a thing in a few words under its name.
private struct ChatSettingLabel: View {
    let title: String
    let symbol: String
    let words: String
    var working = false
    @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 24

    var body: some View {
        HStack(spacing: LK.Spacing.md) {
            Image(systemName: symbol).foregroundStyle(LK.Palette.accent).frame(width: iconWidth)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(words).font(LK.Typography.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if working { ProgressView() }
        }
        .padding(.vertical, 8)
        .frame(minHeight: 48)
        .contentShape(Rectangle())
    }
}

/// How full the chat is, as a bar (the words are under it).
private struct ChatFullBar: View {
    let share: Double

    var body: some View {
        Capsule().fill(LK.Palette.accent.opacity(0.18))
            .frame(height: 8)
            .overlay(alignment: .leading) {
                GeometryReader { space in
                    Capsule().fill(LK.Palette.accent)
                        .frame(width: share == 0 ? 0 : max(space.size.width * share, 8))
                }
            }
            .accessibilityHidden(true)
    }
}

// MARK: - Words

/// What Chat Settings says for each value (no views here, so it can be tested).
enum ChatSettingsWords {
    struct Choice: Identifiable, Equatable {
        let value: String
        let title: String
        var id: String { value }
        init(_ value: String, _ title: String) { self.value = value; self.title = title }
    }

    static let reasoningLevels = [Choice("none", "Off"), Choice("minimal", "Minimal"), Choice("low", "Low"),
                                  Choice("medium", "Medium"), Choice("high", "High"), Choice("xhigh", "Extra High")]
    static let approvalModes = [Choice("manual", "Ask Me"), Choice("smart", "Smart (Hermes decides)"), Choice("off", "Never Ask")]
    static let voiceReplyModes = [Choice("off", "Off"), Choice("voice_notes", "To My Voice Notes"), Choice("always", "Always")]
    static let statusUpdatesChoices = [Choice(StatusUpdates.minimal, "Minimal"), Choice(StatusUpdates.all, "All")]

    private static func title(_ value: String, in choices: [Choice]) -> String {
        choices.first { $0.value == value }?.title ?? value.capitalized
    }

    /// What they do, in a line under their names (tasks use the first one too).
    static let reasoningNote = "How much it thinks before answering. More is slower and costs more."
    static let fastNote = "Quicker answers from models that offer it, at a higher price"

    static func reasoning(_ effort: String) -> String { title(effort, in: reasoningLevels) }
    /// The known levels, and the current one when Hermes has a newer level.
    static func reasoningChoices(current: String) -> [Choice] {
        reasoningLevels.contains { $0.value == current } ? reasoningLevels : reasoningLevels + [Choice(current, reasoning(current))]
    }
    /// Short in the row; the menu explains Smart.
    static func approvals(_ mode: String) -> String { mode == "smart" ? "Smart" : title(mode, in: approvalModes) }
    static func voiceReplies(_ mode: String) -> String { title(mode, in: voiceReplyModes) }
    static func statusUpdates(_ value: String) -> String { title(value, in: statusUpdatesChoices) }

    static func statusUpdatesNote(_ value: String) -> String {
        value == StatusUpdates.all ? "Status Updates: All shows everything Hermes reports."
            : "Status Updates: Minimal shows only failures and decisions. All shows everything, earlier ones too."
    }

    static func personality(_ name: String) -> String { name.isEmpty || name == "none" ? "None" : name.capitalized }
    static func personalityChoices(_ personality: ChatSettingsData.Personality) -> [Choice] {
        [Choice("none", "None")] + personality.options.filter { $0.name != "none" }.map { Choice($0.name, $0.name.capitalized) }
    }

    /// "anthropic/claude-sonnet-5.5" -> "claude-sonnet-5.5"
    static func modelName(_ model: ChatSettingsData.Model?) -> String? {
        guard let name = model?.model.components(separatedBy: "/").last, !name.isEmpty else { return nil }
        return name
    }
    static func modelScope(_ model: ChatSettingsData.Model?) -> String {
        guard let model else { return "Model" }
        return model.this_chat == true ? "Model, this chat only" : "Default model"
    }

    /// How much of the model's memory the chat uses, 0…1; nil when Hermes can't say.
    static func fullness(_ usage: ChatSettingsData.Usage?) -> Double? {
        guard let used = usage?.context_tokens, let total = usage?.context_length, total > 0 else { return nil }
        return min(max(Double(used) / Double(total), 0), 1)
    }
    static func full(_ share: Double?) -> String {
        guard let share else { return "How full: —" }
        let percent = Int((share * 100).rounded())
        if share > 0, percent == 0 { return "This chat is less than 1% full" }
        return "This chat is \(percent)% full"
    }
    static func cost(_ usage: ChatSettingsData.Usage?) -> String {
        LKUsageText.cost(usage?.cost_usd).map { "\($0) so far" } ?? "Cost: —"
    }

    /// The service Direct Voice speaks with: without a key the plugin uses the agent's Hermes voice instead.
    static func directSource(_ info: DirectVoiceInfo) -> String {
        let source = info.settings.source
        return source == "openai" || !(info.keys[source] ?? "").isEmpty ? source : "auto"
    }

    static func couldNotChange(_ error: Error) -> String { "Couldn't change that: \(error.localizedDescription)" }

    /// The voice an agent is heard in. Voice replies always use its Hermes voice when it has one (or the
    /// service Direct Voice talks to), whatever the speaker under a text reply is set to; without one,
    /// the iPhone voice reads everything.
    struct Heard: Equatable {
        /// nil until Direct Voice has said which service it uses.
        let name: String?
        /// Tapping goes to Direct Voice; otherwise to the iPhone voices.
        let isHermes: Bool
        /// What the speaker under a text reply uses, when that's another voice.
        let listen: String?
        let speaks: Bool

        init(hermes: HermesVoiceInfo, direct: String?, settings: AgentVoiceSettings, iphoneVoice: String) {
            isHermes = hermes.available
            speaks = settings.speak != "off"
            guard hermes.available else { name = iphoneVoice; listen = nil; return }
            let own = LKVoiceNames.provider(hermes.provider)
            // Another service is another voice, even when it has the same name.
            let service = ["fish": "Fish Audio", "elevenlabs": "ElevenLabs", "openai": "OpenAI-compatible"][direct ?? ""]
            name = direct == nil ? nil : service ?? own
            let phone = settings.voice == nil ? "the iPhone voice" : "the iPhone voice (\(iphoneVoice))"
            listen = settings.engine != "hermes" ? phone : service == nil ? nil : "its Hermes voice (\(own))"
        }

        func note(agentName: String) -> String {
            guard isHermes else {
                return speaks ? "\(agentName) has no voice set up in Hermes, so the iPhone voice reads replies aloud."
                    : "Tap the speaker under a reply to hear it in the iPhone voice."
            }
            guard let name else { return "Tap the speaker under a text reply to hear it." }
            guard let listen else { return "Tap the speaker under a text reply to hear it in the same voice." }
            return "Voice replies use \(name). The speaker under a text reply uses \(listen)."
        }
    }
}

// MARK: - Status Updates

extension GatewayClient {
    /// Saves a chat's Status Updates; what to tell the user if it didn't work.
    func saveStatusUpdates(_ value: String, for chat: String) async -> String? {
        guard value != statusUpdates(for: chat) else { return nil }
        do {
            try await setStatusUpdates(value, for: chat)
            return nil
        } catch {
            return ChatSettingsWords.couldNotChange(error)
        }
    }
}

// MARK: - The Model button

// The Model button (in a chat's toolbar and in Chat Settings): straight to the model list,
// nothing in the chat (docs/model-picker.md).

extension GatewayClient {
    /// What a card's buttons do, for this agent (docs/prompts.md, docs/model-picker.md).
    func promptActions(for card: PromptCard, in profileId: String) -> LKPromptActions {
        LKPromptActions(
            approve: { choice, reason in
                try await self.answerApproval(card, in: profileId, choice: choice, reason: reason)
            },
            answer: { answers, text in
                try await self.answerQuestion(card, in: profileId, answers: answers, text: text)
            },
            pickModel: { model, provider, confirmed, scope in
                try await self.pickModel(card, in: profileId, model: model, provider: provider,
                                         confirmed: confirmed, scope: scope)
            },
            models: LKModelSource(
                catalog: { provider, models in
                    try await self.modelCatalog(provider: provider, models: models, in: profileId)
                },
                hosts: { model, provider in try await self.modelHosts(model, provider: provider.sent, in: profileId) },
                setRouting: { model, provider, mode, hosts, noTraining, sort in
                    try await self.setRouting(model, provider: provider.sent, mode: mode, hosts: hosts, noTraining: noTraining,
                                              sort: sort, in: profileId)
                }),
            saveLogin: { username, password in
                try await self.saveLogin(card, in: profileId, username: username, password: password)
            },
            savingLogin: savingLogins.contains(card.id),
            loginOwner: card.agent.map(agentName))
    }
}

/// The Model button's sheet for one agent.
struct ModelButtonSheet: View {
    let gateway: GatewayClient
    let profileId: String
    let agentName: String
    /// Only to choose a model (a backup): the chat's model stays.
    var pickOnly: LKModelPickOnly?

    var body: some View {
        LKModelButtonSheet(agentName: agentName, pickOnly: pickOnly,
                           open: { try await gateway.openModelPicker(in: profileId) },
                           actions: { gateway.promptActions(for: $0, in: profileId) },
                           cancel: { await gateway.cancelModelPicker($0, in: profileId) })
    }
}
