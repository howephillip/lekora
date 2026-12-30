import SwiftUI
import PhotosUI

/// A chat with one agent, opened from the agents list (docs/agents-home.md).
public struct WalkingSkeletonPingView: View {
    @ObservedObject public var gateway: GatewayClient
    public let instanceName: String
    /// Name to show until the active agent is known.
    private let fallbackProfileName: String

    private var profileName: String {
        group?.name ?? gateway.activeProfile?.name ?? fallbackProfileName
    }

    private var groupOfferTitle: String {
        let names = [profileName] + (groupOffer ?? []).map(gateway.agentName)
        let list = names.count == 2 ? names.joined(separator: " and ")
            : names.dropLast().joined(separator: ", ") + " and " + (names.last ?? "")
        return "Start a group with \(list)?"
    }

    /// A group chat (docs/group-chats.md): one-to-one controls (voice, calls, model) don't apply.
    private var group: GroupData? {
        // Just deleted: as it was, until this chat has closed (it never looks like a one-to-one chat).
        gateway.group(for: gateway.activeProfileId) ?? (gateway.activeGroupIsGone ? lastGroup : nil)
    }

    @State private var lastGroup: GroupData?
    /// The group whose page is open. As it was when opened, so the page never goes blank under your edits.
    @State private var editingGroup: GroupData?
    /// The chat the text in the message bar was written for: it's only ever sent there.
    @State private var draftChat: String?
    /// Agents @mentioned in a one-to-one chat: offered a group with them (owner, 2026-11-20).
    @State private var groupOffer: [String]?
    @State private var startingGroup = false
    /// Opens another chat (a group just started from this one).
    private var openChat: (String) -> Void
    /// Opens the project this chat is in (docs/projects.md).
    private var openProject: ((String) -> Void)?

    /// In a group, the agent's name above its messages where the speaker changes.
    private var speakerLabels: Set<String> {
        guard group != nil else { return [] }
        var labels = Set<String>()
        let timeLines = LKTime.separatorIds(for: messages)
        var previous: String?
        for entry in messages {
            let speaker = entry.role == .user ? nil : entry.speaker
            if let speaker, speaker != previous || timeLines.contains(entry.id) { labels.insert(entry.id) }
            previous = entry.role == .user ? nil : (entry.speaker ?? previous)
        }
        return labels
    }

    @State private var draft: String = ""
    @FocusState private var inputFocused: Bool
    /// Asks the message bar for the keyboard (it's a UIKit field, see LKPasteTextView).
    @State private var focusRequests = 0
    @State private var scrollPosition = ScrollPosition(edge: .bottom)
    @State private var isAtBottom = true
    @State private var isOnScreen = false
    /// Whether the user is scrolling (dragging or coasting), as opposed to layout or code
    /// moving the list: only the user's scrolling loads older messages.
    @State private var userIsScrolling = false
    @State private var jumpTask: Task<Void, Never>?
    /// Set while a page of older messages loads and the list settles: no further loads,
    /// or the next page would start before this one is back in place.
    @State private var pageInFlight = false
    @Environment(\.scenePhase) private var scenePhase
    /// App Lock (docs/app-lock.md): a locked chat isn't read, and no new reply is read aloud.
    @ObservedObject private var appLock = AppLock.shared
    @ObservedObject private var lockStops = AppLockStops.shared
    /// A reply that would have been read aloud behind the lock: it's read once unlocked.
    @State private var heldByLock: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// How far the messages are dragged left to show their times (as in Messages).
    @State private var timeReveal: CGFloat = 0
    private static let timeRevealWidth: CGFloat = 72
    @State private var restoredDraft = false
    /// Changed on every send: a fresh text box, so nothing the keyboard was still holding
    /// (an autocorrect or prediction) can write the sent text back into it.
    @State private var composerID = 0
    /// Chat Settings sheet, opened by tapping the agent at the top.
    @State private var showingSettings = false
    @State private var showingPastChats = false
    /// New Chat in the "…" menu: being started, started (for the haptic), or why it didn't.
    @State private var startingNewChat = false
    @State private var newChats = 0
    /// The agent whose work a new chat would stop: asked about first.
    @State private var workInTheWay: String?
    @State private var toast: LKToast?
    /// Model in the "…" menu (docs/model-picker.md): straight to the list, nothing in the chat.
    @State private var choosingModel = false
    // Photos and files (docs/files.md).
    @State private var attachments: [LKPendingAttachment] = []
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var choosingPhotos = false
    @State private var choosingFiles = false
    @State private var takingPhoto = false
    /// "From Project" (docs/projects.md): the projects it's offered for, and its sheet.
    @State private var projectsWithFiles: Set<String> = []
    @State private var pickingFromProject: ProjectFilesRequest?
    /// A message that hasn't reached the instance, about to be deleted: asked first.
    @State private var deletingUnsent: String?
    @State private var attachmentProblem: String?
    // Voice notes (docs/voice.md).
    @StateObject private var recorder = VoiceRecorder()
    @StateObject private var player = VoicePlayer()
    @State private var loadingVoice: String?
    // Hearing replies (docs/voice.md §2).
    @StateObject private var speaker = ReplySpeaker()
    @State private var loadingSpeech: String?
    /// Only replies that arrive after the chat opened are spoken by themselves.
    @State private var openedAt = Date()
    /// The chat that was opened then (one screen shows one chat after another).
    @State private var openedChat: String?
    /// Voice mode: how many parts of a reply were handed to the player, and replies being fetched.
    @State private var appendedParts: [String: Int] = [:]
    @State private var pumping: Set<String> = []
    /// Replies the iPhone voice is reading (followed to the end, whatever changes meanwhile).
    @State private var iphoneReading: Set<String> = []
    /// Replies the user cut off by turning voice replies off, or with New Chat: no more of them is played by itself.
    @State private var silenced: Set<String> = []
    /// Hands-free conversation, full screen (docs/voice.md §3); it plays replies itself meanwhile.
    @State private var handsFree = false
    /// The artifact open full screen (docs/artifacts.md).
    @State private var openedArtifact: ArtifactCard?
    /// The files the viewer shows, and the one being fetched to show (`FileToView.id`).
    @State private var openedFiles: FilesToView?
    @State private var openingFile: String?

    /// Agents on your other computers with unread replies (docs/multiple-instances.md).
    private let unreadElsewhere: Int

    /// The computer's name in the header, once there are several (docs/multiple-instances.md).
    private let computerName: String?

    public init(gateway: GatewayClient, instanceName: String, profileName: String, unreadElsewhere: Int = 0,
                computerName: String? = nil, openChat: @escaping (String) -> Void = { _ in },
                openProject: ((String) -> Void)? = nil) {
        self.openChat = openChat
        self.openProject = openProject
        self.gateway = gateway
        self.instanceName = instanceName
        self.fallbackProfileName = profileName
        self.unreadElsewhere = unreadElsewhere
        self.computerName = computerName
    }

    /// How many other agents have unread replies (the count by the back button).
    private var unreadOthers: Int { gateway.otherAgentsWithUnread + unreadElsewhere }

    /// The chat's messages, without the notices its Status Updates setting hides
    /// (docs/status-updates.md): hidden ones never move the list or count as the newest message.
    private var allMessages: [ChatEntry] {
        gateway.visibleEntries(for: gateway.activeProfileId)
    }

    // MARK: Past chats (docs/chats.md): only the current conversation is shown; earlier ones fold away.

    private var currentChat: String? { gateway.currentChat[gateway.activeProfileId] }

    /// Whose chat this is: the chat on screen is one of the agent's (docs/multiple-chats.md).
    private var agentId: String { gateway.activeAgentId }
    /// Set Up a Model is open for this agent.
    @State private var settingUpModel: SetupAgent?

    /// From another conversation than the one going on now. The instance says which conversation
    /// each message is in; a saved message it hasn't told this phone about yet is kept out (dates
    /// can't tell: a resumed conversation began long before messages sent since; owner, 2026-11-15).
    private func isEarlier(_ entry: ChatEntry) -> Bool {
        guard let current = currentChat else { return false }
        if let session = entry.session { return session != current }
        return entry.seq != nil
    }

    private var messages: [ChatEntry] {
        guard currentChat != nil else { return allMessages }
        return allMessages.filter { !isEarlier($0) }
    }

    private var hasEarlierChats: Bool {
        allMessages.contains(where: isEarlier) || (gateway.pastChats[gateway.activeProfileId]?.count ?? 0) > 1
            || hasOtherChats
    }

    private var hasOtherChats: Bool {
        group == nil && gateway.chatKeys(of: agentId).count > 1
    }

    /// A new chat with nothing in it yet.
    private var isEmptyNewChat: Bool {
        gateway.isNotMadeYet(gateway.activeProfileId) && allMessages.isEmpty
    }

    /// An artifact's card: the newest with its preview, older ones as a quiet line.
    @ViewBuilder
    private func artifactCard(_ artifact: ArtifactCard, entry: ChatEntry) -> some View {
        let compact = newestArtifactCards[artifact.artifact_id] != entry.id
        #if canImport(UIKit)
        LKArtifactCard(artifact: artifact, fromUser: entry.role == .user, compact: compact, connected: isConnected,
                       preview: { [gateway] in
                           await ArtifactPreviews.shared.image(for: artifact, gateway: gateway, profileId: gateway.activeProfileId)
                       }) { openedArtifact = artifact }
        #else
        LKArtifactCard(artifact: artifact, fromUser: entry.role == .user, compact: compact) { openedArtifact = artifact }
        #endif
    }

    /// The newest card of each artifact (older cards shrink to a line: it lives at the newest).
    private var newestArtifactCards: [String: String] {
        var newest: [String: String] = [:]
        for entry in messages {
            if let artifact = entry.artifact { newest[artifact.artifact_id] = entry.id }
        }
        return newest
    }

    private var activity: AgentActivity? {
        gateway.agentActivity[gateway.activeProfileId]
    }

    /// The project the current chat is in; not said while offline (the header says that instead).
    private var shownProject: ProjectSummary? {
        guard group == nil, subtitle == nil else { return nil }
        return gateway.project(for: gateway.activeProfileId, session: currentChat)
    }

    /// Hermes' status phrases start with the verb ("is using browser_exec…"): put the
    /// agent's name in front.
    private var statusText: String? {
        guard let status = activity?.status?.trimmingCharacters(in: .whitespaces), !status.isEmpty else { return nil }
        if status.hasPrefix("is ") || status.hasPrefix("has ") {
            return "\(profileName) \(status)"
        }
        return status
    }

    /// Dots while the agent works. Hidden while its reply is already streaming in,
    /// unless Hermes says what it's doing (e.g. running a tool between messages).
    private var showsTypingIndicator: Bool {
        guard let activity else { return false }
        // Waiting for you to answer a card: the agent isn't working, and a disappearing
        // bubble would shift the card under your finger.
        if messages.last?.card?.isOpen() == true { return false }
        let streaming = messages.last?.status == .streaming
        return !streaming || !(activity.status ?? "").isEmpty
    }

    private var canSend: Bool {
        guard !gateway.activeGroupIsGone else { return false }
        // Offline it still goes: it waits on the phone and is sent once connected (docs/message-delivery.md).
        return canWrite && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty)
    }

    /// Connected, or offline with messages kept until the connection is back.
    private var canWrite: Bool { isConnected || gateway.canWorkOffline }

    private var isConnected: Bool {
        if case .connected = gateway.state { return true }
        return false
    }

    /// Only while not connected: what's happening ("Connecting…"). Connected, the header shows the model.
    private var subtitle: String? {
        if isConnected { return nil }
        return "Offline"  // short: the header's other buttons leave little room
    }

    public var body: some View {
        messageList
            .modifier(SetsUpModel(gateway: gateway, agent: group == nil ? agentId : nil, settingUp: $settingUpModel))
            // Scrolled up into older messages: a small button back to the newest one.
            .overlay(alignment: .bottomTrailing) {
                if !isAtBottom {
                    Button {
                        jumpToNewest()
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 34, height: 34)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .padding(.trailing, LK.Spacing.lg)
                    .padding(.bottom, LK.Spacing.sm)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
                    .accessibilityLabel("Newest message")
                }
            }
            .animation(.easeOut(duration: 0.2), value: isAtBottom)
            .lkToast($toast, above: isAtBottom ? 12 : 56)  // over the button back to the newest message
            .background(LK.Canvas.page.ignoresSafeArea())
            .safeAreaBar(edge: .bottom) {
                VStack(spacing: LK.Spacing.sm) {
                    // "@": a group's members; in a one-to-one chat, the other agents (to start a group).
                    if isConnected {
                        let members = group.map { group in group.members.compactMap { id in gateway.profiles.first { $0.profile_id == id } } }
                            ?? gateway.profiles.filter { $0.profile_id != agentId }
                        let mentions = LKMentionMatcher.suggestions(for: draft, members: members)
                            .filter { group != nil || $0.handle != "all" }
                        if !mentions.isEmpty {
                            LKMentionSuggestions(suggestions: mentions, pick: { handle in
                                draft = LKMentionMatcher.complete(draft, with: handle)
                                inputFocused = true
                                focusRequests += 1
                            }, palettes: gateway.avatarPalettes)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                    // Typing "/": this agent's commands, from Hermes (docs/slash-commands.md).
                    let suggestions = group != nil ? [] : LKCommandMatcher.suggestions(
                        for: draft, commands: gateway.commands[gateway.activeProfileId] ?? [])
                    if !suggestions.isEmpty {
                        LKCommandSuggestions(suggestions) { picked in
                            draft = picked.insert
                            inputFocused = true
                            focusRequests += 1
                        }
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    if !attachments.isEmpty {
                        LKAttachmentStrip(attachments) { removed in
                            attachments.removeAll { $0.id == removed.id }
                        }
                    }
                    LKComposer("Message \(profileName)", text: $draft, canSend: canSend,
                               focus: $inputFocused, accessory: AnyView(attachMenu),
                               replacement: voiceBar, replacementID: voiceStage,
                               action: showsMic && group == nil ? AnyView(LKFieldMicButton(action: startRecording)) : nil,
                               onPaste: pasted, focusRequest: focusRequests,
                               onSend: send)
                        .id(composerID)
                        .animation(.spring(duration: 0.42, bounce: 0.22), value: voiceStage)
                        // Haptics: recording started, stopped, and sent or thrown away.
                        .sensoryFeedback(.impact(weight: .medium), trigger: recorder.isRecording) { _, now in now }
                        .sensoryFeedback(.impact(weight: .light), trigger: recorder.draft == nil) { was, _ in !was }
                }
                .animation(.easeOut(duration: 0.15), value: draft.hasPrefix("/"))
            }
            .navigationTitle(profileName)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if group == nil {
                // Hands-free call (docs/voice.md §3).
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        speaker.stop()
                        player.stop()
                        handsFree = true
                    } label: {
                        Image(systemName: "phone").opacity(isConnected ? 1 : 0.8)  // iOS alone hardly dims it
                    }
                    .disabled(!isConnected)
                    .accessibilityLabel("Call")
                    .accessibilityHint("Starts a hands-free call with \(profileName)")
                }
                // Voice replies, one tap away (docs/voice.md §2).
                ToolbarItem(placement: .primaryAction) {
                    ChatVoiceButton(settings: voiceSettings,
                                    ready: isConnected && gateway.voiceSettings[gateway.activeProfileId] != nil,
                                    hasHermesVoice: gateway.hermesVoice[gateway.activeProfileId]?.available != false,
                                    choose: setVoiceMode)
                }
                // Everything else (docs/chat-screen.md).
                ToolbarItem(placement: .primaryAction) {
                    ChatMoreMenu(gateway: gateway, connected: isConnected, startingNewChat: startingNewChat,
                                 chooseModel: { choosingModel = true }, chooseStyle: setVoiceStyle, newChat: { newChat(in: gateway.activeProfileId) },
                                 pastChats: { showingPastChats = true }, settings: { showingSettings = true })
                }
                }
                ToolbarItem(placement: .title) {
                    HStack(spacing: 6) {
                        // Next to the standard back button (which keeps the swipe-back gestures): how many
                        // other agents have unread replies (docs/agents-home.md). In here, not a bar item of
                        // its own: on a small iPhone that left the agent no room, and iOS hid it.
                        if unreadOthers > 0 { unreadBadge }
                        // In a project, its name is under the agent's and opens it (docs/projects.md).
                        if let project = shownProject, let openProject {
                            ChatHeaderProject(gateway: gateway, profileName: profileName, project: project,
                                              computer: computerName, working: activity != nil, unread: unreadOthers,
                                              settings: { showingSettings = true }, open: { openProject(project.id) })
                        } else {
                        Button { if let group { editingGroup = group } else { showingSettings = true } } label: {
                            ChatHeaderTitle(gateway: gateway, profileName: profileName, computer: computerName, connection: subtitle,
                                            working: activity != nil, unread: unreadOthers)
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint(group != nil ? "Opens the group's name and members" : "Opens chat settings")
                        }
                    }
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // the bar's height is fixed
                }
            }
            #endif
            .sensoryFeedback(.success, trigger: newChats)
            .alert("\(workInTheWay.map(gateway.agentName) ?? profileName) is still working",
                   isPresented: Binding(get: { workInTheWay != nil }, set: { if !$0 { workInTheWay = nil } }),
                   presenting: workInTheWay) { profileId in
                Button("Stop and Start New", role: .destructive) { newChat(in: profileId, stoppingWork: true) }
                Button("Keep Working", role: .cancel) {}
            } message: { _ in
                Text("A new chat stops what it's doing. This chat stays in All Chats.")
            }
            // New messages count as read only while the chat is on screen with the app in front.
            .onAppear {
                isOnScreen = true
                updateVisibility()
                if !restoredDraft {  // once: a later onAppear must not bring back sent text
                    restoredDraft = true
                    draftChat = gateway.activeProfileId
                    draft = gateway.drafts[gateway.activeProfileId] ?? ""
                    attachments = gateway.draftAttachments[gateway.activeProfileId] ?? []
                }
                if openedChat == nil { openedChat = gateway.activeProfileId }
                takeBackRecording()
            }
            .onChange(of: draft) { _, text in
                gateway.drafts[draftChat ?? gateway.activeProfileId] = text.isEmpty ? nil : text
            }
            // Kept as they're chosen, so a chat holding only a photo is known to hold something.
            .onChange(of: attachments) { _, held in
                gateway.draftAttachments[draftChat ?? gateway.activeProfileId] = held.isEmpty ? nil : held
            }
            .onChange(of: gateway.activeProfileId) { _, _ in
                swapDraft()
                showingAnotherChat()
            }
            .onChange(of: gateway.group(for: gateway.activeProfileId), initial: true) { _, now in
                if let now { lastGroup = now }
            }
            .onChange(of: gateway.activeGroupIsGone) { _, gone in
                if gone { editingGroup = nil }
            }
            // This agent's commands; again once connected, if the chat opened offline.
            .task(id: "\(gateway.activeProfileId)|\(isConnected)|\(gateway.isNotMadeYet(gateway.activeProfileId))") {
                if isConnected, group == nil {
                    await gateway.loadVoiceSettings(for: gateway.activeProfileId)
                    // A new chat has nothing to ask about until its first message.
                    if !gateway.isNotMadeYet(gateway.activeProfileId) {
                        await gateway.loadSettings(for: gateway.activeProfileId)
                    }
                    await gateway.loadChats(for: gateway.activeProfileId)
                    await gateway.loadCommands(for: gateway.activeProfileId)
                }
            }
            .confirmationDialog(groupOfferTitle, isPresented: Binding(get: { groupOffer != nil },
                                                                     set: { if !$0 { groupOffer = nil } }),
                                titleVisibility: .visible) {
                if let members = groupOffer {
                    Button("Start Group") { startGroup(with: members) }
                    Button("Send to \(profileName) Only") { sendNow() }
                    Button("Cancel", role: .cancel) {}
                }
            } message: {
                Text("A group chat with them that starts with your recent messages here (up to 5). This chat stays as it is.")
            }
            .sheet(item: $editingGroup) { opened in
                GroupEditorView(gateway: gateway, group: gateway.group(for: opened.key) ?? opened)
            }
            .sheet(isPresented: $showingSettings) {
                ChatSettingsView(gateway: gateway, profileId: gateway.activeProfileId, agentName: profileName)
                    .presentationDetents([.large])
            }
            .sheet(isPresented: $choosingModel) {
                ModelButtonSheet(gateway: gateway, profileId: gateway.activeProfileId, agentName: profileName)
            }
            // Opened by a push: once it has slid in and the message bar is measured, show
            // the newest message in full.
            .task {
                try? await Task.sleep(nanoseconds: 400_000_000)
                isAtBottom = true
                scrollToBottom(animated: false)
                focusIfNew()  // New Chat from Home: straight to typing
            }
            .onDisappear {
                isOnScreen = false
                updateVisibility()
                player.stop()
                gateway.draftAttachments[draftChat ?? gateway.activeProfileId] = attachments.isEmpty ? nil : attachments
                setRecordingAside(for: draftChat ?? gateway.activeProfileId) { if isOnScreen { takeBackRecording() } }
                speaker.stop()
            }
            .onChange(of: scenePhase) { _, phase in
                updateVisibility()
                playHeldByLock(phase)
            }
            .onChange(of: appLock.isLocked) { _, _ in
                updateVisibility()
                playHeldByLock(scenePhase)
            }
            // Stopped from the lock screen: the rest of that reply stays quiet too.
            .onChange(of: lockStops.soundsStopped) { _, _ in
                heldByLock = nil
                hush()
            }
            // The old chat folds away with its pause button: it doesn't talk on.
            .onChange(of: gateway.newChatStarts[gateway.activeProfileId]) { _, _ in hush() }
            // Speak replies by themselves, as the agent's settings say (docs/voice.md §2).
            .onChange(of: newestReply) { _, reply in
                if let reply { autoSpeak(reply) }
            }
            // Voice mode: play each spoken part of the newest reply as it arrives.
            .onChange(of: newestLiveParts) { old, live in
                guard let live else { return }
                if live.count != old?.count || live.id != old?.id { playLiveParts(live) }
                if live.done { player.expectsMore = false }
            }
            // Hanging up ends what was being said: the chat doesn't start reading it out from the beginning.
            .onChange(of: handsFree) { _, inCall in
                if !inCall, let reply = messages.last(where: { $0.role == .agent }) { silenced.insert(reply.id) }
            }
            #if os(iOS)
            .sheet(isPresented: $showingPastChats) {
                NavigationStack {
                    PastChatsView(gateway: gateway, profileId: agentId, agentName: profileName, standalone: true)
                }
            }
            .fullScreenCover(item: $openedArtifact) { artifact in
                ArtifactViewer(gateway: gateway, profileId: gateway.activeProfileId, artifactId: artifact.artifact_id,
                               agentName: profileName, title: artifact.title)
            }
            .fullScreenCover(isPresented: $handsFree) {
                HandsFreeView(gateway: gateway, agentName: profileName)
            }
            #endif
            .photosPicker(isPresented: $choosingPhotos, selection: $photoItems,
                          maxSelectionCount: max(GatewayClient.maxFilesPerMessage - attachments.count, 1),
                          matching: .any(of: [.images, .videos]))
            .onChange(of: photoItems) { _, items in
                guard !items.isEmpty else { return }
                photoItems = []
                let chat = gateway.activeProfileId
                Task {
                    for (index, item) in items.enumerated() {
                        do { addAttachment(try await AttachmentImport.fromPhotos(item, index: index), for: chat) }
                        catch { attachmentProblem = error.localizedDescription }
                    }
                }
            }
            .choosingFiles(isPresented: $choosingFiles) { result in
                switch result {
                case .success(let urls):
                    for url in urls {
                        do { addAttachment(try AttachmentImport.fromFile(url)) }
                        catch { attachmentProblem = error.localizedDescription }
                    }
                case .failure(let error):
                    attachmentProblem = error.localizedDescription
                }
            }
            #if os(iOS)
            .fullScreenCover(isPresented: $takingPhoto) {
                CameraPicker { image in
                    do { addAttachment(try AttachmentImport.fromCamera(image)) }
                    catch { attachmentProblem = error.localizedDescription }
                }
                .ignoresSafeArea()
            }
            #endif
            .modifier(FromProject(gateway: gateway, projectId: shownProject?.id, offered: $projectsWithFiles,
                                  request: $pickingFromProject, attach: addAttachment(_:for:)))
            .fileViewer($openedFiles)
            .letsGo(of: $openingFile, elsewhere: elsewhere, chat: gateway.activeProfileId)
            .alert("Can't attach that", isPresented: Binding(get: { attachmentProblem != nil },
                                                            set: { if !$0 { attachmentProblem = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(attachmentProblem ?? "")
            }
    }

    /// One message in the list: a time line before it if due, then its bubble(s).
    @ViewBuilder
    private func messageRow(_ entry: ChatEntry, showsTime: Bool, showsSpeaker: Bool = false) -> some View {
            if showsTime, let date = entry.date {
                LKTimeSeparator(date)
            }
            if let speaker = entry.speaker, showsSpeaker {
                // Who's talking, in a group (docs/group-chats.md).
                HStack(spacing: LK.Spacing.xs) {
                    LKAgentAvatar(id: speaker, palette: gateway.avatarPalettes[speaker], size: 20)
                    Text(gateway.agentName(speaker))
                        .font(LK.Typography.captionStrong)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.top, LK.Spacing.xs)
                .accessibilityElement(children: .combine)
            }
            if let app = entry.fromApp, entry.role == .user || entry.role == .agent {
                // A turn taken in another app on this chat's conversation (docs/continuity.md).
                LKFromAppCaption(app, fromUser: entry.role == .user)
            }
            if entry.role == .system {
                LKSystemNotice(entry.text)
            } else if let tree = entry.delegation {
                // Work the agent delegated, as a live tree (docs/delegation.md). It only shows: the chat stays free.
                LKDelegationCard(tree, agentName: entry.speaker.map(gateway.agentName) ?? profileName, nameFor: gateway.agentName,
                                 stop: entry.seq.map { seq in
                                     { helperId in try await gateway.stopHelpers(profileId: entry.profileId, seq: seq, helperId: helperId) }
                                 },
                                 taskView: { board, task in
                                     AnyView(TaskDetailView(gateway: gateway, boardSlug: board, taskId: task, board: nil))
                                 })
            } else if let card = entry.card, card.kind.isKnown {
                LKPromptCard(card, agentName: entry.speaker.map(gateway.agentName) ?? profileName, actions: promptActions(for: card))
            } else if let artifact = entry.artifact {
                // An artifact made or changed (docs/artifacts.md): a card that opens it.
                artifactCard(artifact, entry: entry)
                    .offset(x: -timeReveal)
                    .modifier(TimeReveal(date: entry.date, reveal: timeReveal, width: Self.timeRevealWidth))
                if !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    LKMessageBubble(entry.text, from: entry.role == .user ? .user : .agent, delivery: delivery(for: entry))
                        .offset(x: -timeReveal)
                }
            } else if let review = entry.review, !review.isEmpty {
                // Comments on an artifact's lines, sent together (docs/artifacts.md, "Comments").
                LKReviewCard(artifact: entry.about, comments: review) {
                    if let about = entry.about { openedArtifact = about }
                }
                .offset(x: -timeReveal)
                .modifier(TimeReveal(date: entry.date, reveal: timeReveal, width: Self.timeRevealWidth))
                if !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    LKMessageBubble(entry.text, from: .user, delivery: delivery(for: entry))
                        .offset(x: -timeReveal)
                } else {
                    fileOnlyStatus(for: entry)
                }
            } else {
                if let about = entry.about {
                    LKArtifactChip(artifact: about) { openedArtifact = about }
                        .offset(x: -timeReveal)
                }
                if isVoiceReply(entry), !(spokenParts(entry).isEmpty && voiceProblem(entry) != nil) {
                    SpokenReplyBubble(entry: entry, parts: spokenParts(entry), live: isLiveSpoken(entry),
                                      personality: voiceStyle(entry) == "personality",
                                      problem: voiceProblem(entry), gateway: gateway, player: player)
                        .modifier(LKCopyMenu(String(LKMessageBubble.markdown(entry.text).characters), copyLabel: "Copy Text"))
                        .offset(x: -timeReveal)
                        .modifier(TimeReveal(date: entry.date, reveal: timeReveal, width: Self.timeRevealWidth))
                } else if let voice = entry.voice, let file = entry.files?.first {
                    LKVoiceFollowing(player.currentId == entry.id ? player.position : nil) { progress in
                        LKVoiceBubble(voice, fromUser: entry.role == .user, transcript: entry.transcript,
                                      isPlaying: player.currentId == entry.id && player.isPlaying,
                                      progress: progress,
                                      loading: loadingVoice == entry.id,
                                      onToggle: { toggleVoice(entry, file: file) },
                                      onSeek: { seekVoice(entry, file: file, to: $0) })
                    }
                        .modifier(LKCopyMenu(entry.transcript, copyLabel: "Copy Transcript"))
                        .offset(x: -timeReveal)
                        .modifier(TimeReveal(date: entry.date, reveal: timeReveal, width: Self.timeRevealWidth))
                    fileOnlyStatus(for: entry)
                } else if let files = entry.files, !files.isEmpty {
                    // Audio files play right here; everything else shows as files (docs/files.md).
                    ForEach(files.filter { $0.kind == "audio" }) { file in
                        let id = "\(entry.id)-\(file.id)"
                        LKVoiceFollowing(player.currentId == id ? player.position : nil) { progress in
                            LKAudioFileBubble(file, fromUser: entry.role == .user,
                                              isPlaying: player.currentId == id && player.isPlaying,
                                              progress: progress,
                                              loading: loadingVoice == id,
                                              onToggle: { toggleAudio(id: id, file: file) },
                                              onSeek: { fraction in
                                                  if let url = gateway.cachedFileURL(file) { player.seek(id: id, url: url, to: fraction) }
                                              })
                        }
                            .offset(x: -timeReveal)
                            .modifier(TimeReveal(date: entry.date, reveal: timeReveal, width: Self.timeRevealWidth))
                    }
                    let others = files.filter { $0.kind != "audio" }
                    if !others.isEmpty {
                        LKMessageFiles(others, fromUser: entry.role == .user, opening: openingFile,
                                       instance: gateway.savedHost?.instanceId, ready: isConnected && !handsFree,
                                       load: { file in try? await gateway.fileURL(for: file) },
                                       picture: { file in await gateway.pictureFile(file) },
                                       open: { file in openFile(file, among: others) })
                            .offset(x: -timeReveal)
                            .modifier(TimeReveal(date: entry.date, reveal: timeReveal, width: Self.timeRevealWidth))
                    }
                }
                if entry.voice != nil || (isVoiceReply(entry) && !(spokenParts(entry).isEmpty && voiceProblem(entry) != nil)) {
                    EmptyView()
                } else if entry.files?.isEmpty == false && entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    fileOnlyStatus(for: entry)  // just photos or files: no empty text bubble
                } else {
                    LKMessageBubble(entry.text, from: entry.role == .user ? .user : .agent,
                                    delivery: delivery(for: entry))
                        .offset(x: -timeReveal)
                        .overlay(alignment: .bottomLeading) {
                            if entry.role == .agent, entry.status != .streaming,
                               !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                LKListenButton(speaking: isSpeaking(entry), loading: loadingSpeech == entry.id) {
                                    listen(to: entry)
                                }
                                .padding(.leading, LK.Spacing.xs)
                                .offset(x: -timeReveal, y: 26)
                            }
                        }
                        .padding(.bottom, entry.role == .agent && entry.status != .streaming ? 22 : 0)
                        .overlay(alignment: .trailing) {
                            if let date = entry.date {
                                Text(date.formatted(date: .omitted, time: .shortened))
                                    .font(LK.Typography.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize()
                                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // fits the strip it slides into
                                    .offset(x: Self.timeRevealWidth - timeReveal)
                                    .opacity(timeReveal / Self.timeRevealWidth)
                                    .accessibilityHidden(true)
                            }
                        }
                    if isVoiceReply(entry), let problem = voiceProblem(entry) {
                        // Voice mode, but its audio couldn't be made: the text, and why.
                        Label(problem, systemImage: "exclamationmark.triangle.fill")
                            .font(LK.Typography.caption)
                            .foregroundStyle(LK.Palette.warning)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            if entry.role == .user { undeliveredActions(for: entry) }
    }

    // MARK: - Hearing replies (docs/voice.md §2)

    private var voiceSettings: AgentVoiceSettings {
        gateway.voiceSettings[gateway.activeProfileId] ?? .standard
    }

    private var usesHermesVoice: Bool {
        voiceSettings.engine == "hermes" && gateway.hermesVoice[gateway.activeProfileId]?.available == true
    }

    private func isSpeaking(_ entry: ChatEntry) -> Bool {
        speaker.speakingId == entry.id || (player.currentId == "speech-" + entry.id && player.isPlaying)
    }

    /// The Listen button: the whole reply, or stop.
    private func listen(to entry: ChatEntry) {
        if isSpeaking(entry) {
            speaker.stop()
            player.stop()
            return
        }
        speaker.stop()
        player.stop()
        if usesHermesVoice, let seq = entry.seq {
            playHermesSpeech(entry, seq: seq)
        } else {
            speaker.speak(id: entry.id, text: entry.text, settings: voiceSettings)
        }
    }

    private func playHermesSpeech(_ entry: ChatEntry, seq: Int) {
        loadingSpeech = entry.id
        let profileId = gateway.activeProfileId
        Task {
            defer { loadingSpeech = nil }
            do {
                let urls = try await gateway.hermesSpeech(for: seq, in: profileId)
                guard profileId == gateway.activeProfileId else { return }
                player.expectsMore = false
                player.play(id: "speech-" + entry.id, urls: urls, from: 0)
            } catch {
                // Hermes' voice failed: say it with the iPhone's instead.
                speaker.speak(id: entry.id, text: entry.text, settings: voiceSettings)
            }
        }
    }

    /// Voice mode: the id a reply's spoken parts arrive under.
    private func voiceKey(_ entry: ChatEntry) -> String { entry.voiceKey ?? entry.id }

    /// Voice mode: this reply is a voice note, from its first word (never text first).
    private func isVoiceReply(_ entry: ChatEntry) -> Bool {
        entry.role == .agent && (entry.voicing != nil || gateway.voiceReplies[voiceKey(entry)] != nil
                                 || entry.spoken?.isEmpty == false)
    }

    /// Its spoken parts so far (saved, or still arriving).
    private func spokenParts(_ entry: ChatEntry) -> [ChatFile] {
        if let saved = entry.spoken, !saved.isEmpty { return saved }
        return gateway.liveSpeech[voiceKey(entry)] ?? []
    }

    private func voiceStyle(_ entry: ChatEntry) -> String {
        entry.voicing ?? gateway.voiceReplies[voiceKey(entry)]?.style ?? "tts"
    }

    private func voiceProblem(_ entry: ChatEntry) -> String? {
        entry.voiceProblem ?? gateway.voiceReplies[voiceKey(entry)]?.problem
    }

    /// Still being spoken: more parts will come.
    private func isLiveSpoken(_ entry: ChatEntry) -> Bool {
        entry.spoken == nil && voiceProblem(entry) == nil
    }

    /// Voice replies off (nil), or on in this style (tts | personality).
    private func setVoiceMode(_ style: String?) {
        // Off and on again keeps "To My Voice Notes".
        let lastOn = "voice.lastOn.\(gateway.savedHost?.instanceId ?? "").\(agentId)"
        if style == nil {
            hush()
            if voiceSettings.repliesOn { UserDefaults.standard.set(voiceSettings.speak, forKey: lastOn) }
        }
        saveVoice(voiceSettings.replying(in: style, lastOn: UserDefaults.standard.string(forKey: lastOn)))
    }

    /// Quiet now, and for the rest of a reply that's still being spoken.
    private func hush() {
        if let reply = messages.last(where: { $0.role == .agent }) { silenced.insert(reply.id) }
        iphoneReading.removeAll()
        speaker.stop()
        player.stop()
    }

    /// Voice Style in the "…" menu: only the style, as in Chat Settings; voice replies stay as they are.
    private func setVoiceStyle(_ style: String) {
        let on = voiceSettings.repliesOn
        saveVoice(voiceSettings.styled(style),
                  done: on ? nil : "\(style == "personality" ? "Personality Voice" : "Plain Voice") is set. Voice replies are still off.")
    }

    private func saveVoice(_ settings: AgentVoiceSettings, done: String? = nil) {
        let profileId = gateway.activeProfileId
        // All of them are saved together: never over ones the instance hasn't sent yet.
        guard gateway.voiceSettings[profileId] != nil else { return }
        Task {
            do {
                try await gateway.setVoiceSettings(settings, for: profileId)
                if let done { toast = LKToast(text: done) }
            } catch {
                toast = LKToast(text: "Couldn't change the voice: \(error.localizedDescription)")
            }
        }
    }

    /// Straight away, no question (owner's decision): the old chat stays in Past Chats. Only while the
    /// agent is working it asks first, because Hermes stops that work at once.
    /// Another chat is on the same screen: nothing of the one before goes on here.
    private func showingAnotherChat() {
        openedAt = Date()
        openedChat = gateway.activeProfileId
        heldByLock = nil
        iphoneReading.removeAll()
        speaker.stop()
        player.stop()
        groupOffer = nil
        workInTheWay = nil
        deletingUnsent = nil
        pageInFlight = false
        timeReveal = 0
        focusIfNew()
    }

    /// A new, empty chat: the keyboard is up, ready to type.
    private func focusIfNew() {
        let chat = gateway.activeProfileId
        guard isEmptyNewChat else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 450_000_000)  // once a sheet or menu over it has gone
            guard isOnScreen, gateway.activeProfileId == chat else { return }
            inputFocused = true
            focusRequests += 1
        }
    }

    private func newChat(in profileId: String, stoppingWork: Bool = false) {
        // Beside the others, at once: nothing stops (docs/multiple-chats.md).
        let before = gateway.activeProfileId
        let holds = !draft.isEmpty || !attachments.isEmpty || recorder.isRecording || recorder.isFinishing
            || recorder.draft != nil
        if let opened = gateway.newChat(with: profileId, leaving: holds ? before : nil) {
            newChats += 1
            if opened == before { focusIfNew() }  // the empty one already on screen
            return
        }
        guard !startingNewChat else { return }
        startingNewChat = true
        Task {
            defer { startingNewChat = false }
            do {
                try await gateway.startNewChat(in: profileId, stoppingWork: stoppingWork)
                newChats += 1
            } catch is NewChatWouldStopWork {
                workInTheWay = profileId
            } catch {
                toast = LKToast(text: "Couldn't start a new chat: \(error.localizedDescription)")
            }
        }
    }

    /// The newest voice reply's parts, to play each as it arrives.
    private var newestLiveParts: LiveParts? {
        guard let entry = messages.last(where: { $0.role == .agent }), isVoiceReply(entry) else { return nil }
        return LiveParts(id: entry.id, count: spokenParts(entry).count, done: !isLiveSpoken(entry))
    }

    /// Plays the newest reply's parts strictly in order, each once, as they arrive.
    private func playLiveParts(_ live: LiveParts) {
        guard !handsFree, !recorder.isRecording, recorder.draft == nil, openedChat == gateway.activeProfileId,
              let entry = messages.last(where: { $0.id == live.id }),
              entry.status == .streaming || (entry.date ?? .distantPast) > openedAt,
              !pumping.contains(live.id), !silenced.contains(live.id) else { return }
        // Behind App Lock only a reply already being played goes on. A new one isn't counted as played.
        if appLock.isLocked, player.currentId != live.id { heldByLock = live.id; return }
        guard scenePhase == .active else { return }
        pumping.insert(live.id)
        Task {
            defer { pumping.remove(live.id) }
            while let entry = messages.last(where: { $0.id == live.id }) {
                let parts = spokenParts(entry)
                let next = appendedParts[live.id, default: 0]
                guard next < parts.count else { break }
                guard let url = try? await gateway.fileURL(for: parts[next]) else { break }
                guard !silenced.contains(live.id) else { break }  // turned off meanwhile
                if appLock.isLocked, player.currentId != live.id { heldByLock = live.id; break }  // locked meanwhile
                player.expectsMore = isLiveSpoken(entry) || next + 1 < parts.count
                player.append(id: live.id, url: url)
                appendedParts[live.id] = next + 1
            }
        }
    }

    /// The newest reply (and whether it's still being written), to speak it as it comes.
    private var newestReply: SpeakableReply? {
        guard let entry = messages.last(where: { $0.role == .agent }) else { return nil }
        return SpeakableReply(id: entry.id, text: entry.text, final: entry.status != .streaming)
    }

    private func autoSpeak(_ reply: SpeakableReply) {
        guard !silenced.contains(reply.id) else { return }
        if appLock.isLocked, speaker.speakingId != reply.id { heldByLock = reply.id; return }
        // Once the iPhone voice started a reply, it reads it to the end.
        if iphoneReading.contains(reply.id) {
            speaker.follow(id: reply.id, text: reply.text, final: reply.final, settings: voiceSettings)
            if reply.final { iphoneReading.remove(reply.id) }
            return
        }
        guard !handsFree, voiceSettings.speak != "off", scenePhase == .active, !recorder.isRecording, recorder.draft == nil,
              openedChat == gateway.activeProfileId,
              let entry = messages.last(where: { $0.id == reply.id }), !isVoiceReply(entry),
              entry.status == .streaming || (entry.date ?? .distantPast) > openedAt else { return }
        if voiceSettings.speak == "voice_notes" {
            // Only replies to a voice note.
            guard let index = messages.firstIndex(where: { $0.id == reply.id }),
                  messages[..<index].last(where: { $0.role == .user })?.voice != nil else { return }
        }
        // With a Hermes voice the instance sends the reply as a voice note; only an agent known
        // to have none is read aloud with the iPhone voice instead.
        guard gateway.hermesVoice[gateway.activeProfileId]?.available == false else { return }
        iphoneReading.insert(reply.id)
        speaker.follow(id: reply.id, text: reply.text, final: reply.final, settings: voiceSettings)
        if reply.final { iphoneReading.remove(reply.id) }
    }

    /// The reply that waited behind App Lock, from its start, once Lekora is open and in front.
    private func playHeldByLock(_ phase: ScenePhase) {
        guard !appLock.isLocked, phase == .active, let id = heldByLock else { return }
        heldByLock = nil
        if let live = newestLiveParts, live.id == id {
            playLiveParts(live)
            if live.done { player.expectsMore = false }
        }
        if let reply = newestReply, reply.id == id { autoSpeak(reply) }
    }

    // MARK: - Voice notes (docs/voice.md)

    /// The mic sits in the message bar while there's nothing typed or attached.
    private var showsMic: Bool {
        canWrite && attachments.isEmpty
            && draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// While recording, and while a recorded note waits to be sent, the whole bar is the
    /// voice note (as in Messages).
    private var voiceBar: AnyView? {
        if recorder.isRecording {
            return AnyView(LKRecordingNow(meter: recorder.meter) {
                Task { await recorder.stop() }
            })
        }
        if let note = recorder.draft {
            return AnyView(LKVoiceFollowing(player.currentId == Self.draftId ? player.position : nil) { progress in
                LKVoiceDraftBar(
                    duration: note.duration, waveform: note.waveform,
                    isPlaying: player.currentId == Self.draftId && player.isPlaying,
                    progress: progress,
                    busy: recorder.isFinishing,
                    onDiscard: { player.stop(); recorder.discard() },
                    onToggle: { player.toggle(id: Self.draftId, url: note.url) },
                    onSeek: { player.seek(id: Self.draftId, url: note.url, to: $0) },
                    onRecordMore: startRecording,
                    onSend: sendRecording)
            })
        }
        if recorder.isFinishing {
            return AnyView(ProgressView().frame(maxWidth: .infinity, minHeight: 44))
        }
        return nil
    }

    private static let draftId = "voice-draft"

    /// idle / recording / review, for the bar's animation.
    private var voiceStage: String {
        if recorder.isRecording { return "recording" }
        if recorder.draft != nil || recorder.isFinishing { return "review" }
        return "idle"
    }

    /// Tap the mic (or "+" on a recorded note): recording starts, no need to hold.
    private func startRecording() {
        player.stop()
        speaker.stop()
        Task {
            guard await recorder.requestPermission() else {
                attachmentProblem = "Lekora needs the microphone for voice notes. You can allow it in Settings › Lekora."
                return
            }
            do {
                try recorder.start()
            } catch {
                attachmentProblem = "Couldn't start recording: \(error.localizedDescription)"
            }
        }
    }

    private func sendRecording() {
        player.stop()
        guard let note = recorder.takeDraft() else { return }
        isAtBottom = true
        scrollToBottom(animated: true)
        do {
            // Kept in the chat until the instance has it; only then is it safe to let go of the recording.
            try gateway.sendVoiceNote(at: note.url, duration: note.duration, waveform: note.waveform,
                                      to: draftChat ?? gateway.activeProfileId)
            try? FileManager.default.removeItem(at: note.url)
        } catch {
            recorder.putBack(note)
            attachmentProblem = "The voice note didn't send: \(error.localizedDescription)"
        }
    }

    /// Leaving the chat: a note being recorded or waiting to be sent stays with the chat it was made in.
    private func setRecordingAside(for chat: String, then next: @escaping () -> Void = {}) {
        guard recorder.isRecording || recorder.isFinishing || recorder.draft != nil else { return next() }
        Task { [recorder, gateway] in
            if let note = await recorder.setAside() { gateway.draftRecordings[chat] = note }
            next()
        }
    }

    /// Back in the chat: its unsent note is where it was.
    private func takeBackRecording() {
        guard let note = gateway.draftRecordings[gateway.activeProfileId],
              !recorder.isRecording, !recorder.isFinishing, recorder.draft == nil else { return }
        gateway.draftRecordings[gateway.activeProfileId] = nil
        recorder.putBack(note)
    }

    /// Plays a voice note (fetching it from the instance first if needed), or pauses it.
    private func toggleVoice(_ entry: ChatEntry, file: ChatFile) {
        openingFile = nil  // a file on its way doesn't open over it
        if let url = gateway.cachedFileURL(file) {
            player.toggle(id: entry.id, url: url)
            return
        }
        loadingVoice = entry.id
        Task {
            defer { loadingVoice = nil }
            if let url = try? await gateway.fileURL(for: file) { player.toggle(id: entry.id, url: url) }
        }
    }

    /// An audio file (not a voice note): downloaded once, then played like a voice note.
    private func toggleAudio(id: String, file: ChatFile) {
        openingFile = nil
        if let url = gateway.cachedFileURL(file) {
            player.toggle(id: id, url: url)
            return
        }
        loadingVoice = id
        Task {
            defer { loadingVoice = nil }
            if let url = try? await gateway.fileURL(for: file) { player.toggle(id: id, url: url) }
        }
    }

    private func seekVoice(_ entry: ChatEntry, file: ChatFile, to fraction: Double) {
        guard let url = gateway.cachedFileURL(file) else { return }
        player.seek(id: entry.id, url: url, to: fraction)
    }

    // MARK: - Photos and files (docs/files.md)

    private var attachMenu: some View {
        Menu {
            Button("Photo Library", systemImage: "photo.on.rectangle") { choosingPhotos = true }
            #if os(iOS)
            if CameraPicker.isAvailable {
                Button("Take Photo", systemImage: "camera") { takingPhoto = true }
            }
            #endif
            ChooseFilesButton { choosingFiles = true }
            if let project = shownProject, projectsWithFiles.contains(project.id) {
                Button("From Project", systemImage: "doc.on.doc") {
                    pickingFromProject = ProjectFilesRequest(chat: gateway.activeProfileId, projectId: project.id,
                                                             room: GatewayClient.maxFilesPerMessage - attachments.count)
                }
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 18, weight: .semibold))
                .frame(width: 30, height: 30)
        }
        .menuOrder(.fixed)  // same order every time: Photo Library at the top
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .disabled(!canWrite || attachments.count >= GatewayClient.maxFilesPerMessage)
        .accessibilityLabel("Add photos or files")
    }

    /// Photos and files pasted into the message bar (docs/files.md), like ones chosen with +.
    private func pasted(_ providers: [NSItemProvider]) {
        guard canWrite else {
            attachmentProblem = "Photos and files go once \(instanceName) is connected."
            return
        }
        let chat = gateway.activeProfileId
        Task {
            for (index, provider) in providers.enumerated() {
                do {
                    addAttachment(try await AttachmentImport.fromPasted(provider, index: index), for: chat)
                } catch {
                    attachmentProblem = error.localizedDescription
                }
            }
        }
    }

    /// `chat`: where it was chosen (another may be shown by the time it's ready).
    private func addAttachment(_ item: LKPendingAttachment, for chat: String? = nil) {
        if let chat, chat != gateway.activeProfileId {
            let waiting = gateway.draftAttachments[chat] ?? []
            if waiting.count < GatewayClient.maxFilesPerMessage { gateway.draftAttachments[chat] = waiting + [item] }
            return
        }
        guard attachments.count < GatewayClient.maxFilesPerMessage else {
            attachmentProblem = "Up to \(GatewayClient.maxFilesPerMessage) photos or files per message."
            return
        }
        attachments.append(item)
    }

    /// "Sending…" / "Not delivered" under a message that is only photos or files.
    @ViewBuilder
    private func fileOnlyStatus(for entry: ChatEntry) -> some View {
        switch delivery(for: entry) {
        case .sending:
            Text(gateway.uploadProgress[entry.id].map { "Sending… \(Int($0 * 100))%" } ?? "Sending…")
                .monospacedDigit()
                .font(LK.Typography.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
        case .waiting:
            Label("Offline · sends when connected", systemImage: "clock")
                .font(LK.Typography.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
        case .failed(let reason):
            Label("Not delivered: \(reason)", systemImage: "exclamationmark.circle")
                .font(LK.Typography.caption).foregroundStyle(LK.Palette.danger)
                .frame(maxWidth: .infinity, alignment: .trailing)
        default:
            EmptyView()
        }
    }

    /// Under a message that wasn't delivered, or may not have arrived (docs/message-delivery.md): what the user can do.
    @ViewBuilder
    private func undeliveredActions(for entry: ChatEntry) -> some View {
        let undelivered = Self.isUndelivered(entry)
        if undelivered || gateway.canDeleteUnsent(entry.id) {
            VStack(alignment: .trailing, spacing: 0) {
                if entry.status == .unconfirmed {
                    Label("May not have arrived", systemImage: "questionmark.circle")
                        .foregroundStyle(LK.Palette.warning)
                }
                HStack(spacing: LK.Spacing.lg) {
                    if gateway.canDeleteUnsent(entry.id) {
                        Button("Delete") { deletingUnsent = entry.id }
                            .foregroundStyle(.secondary)
                            .confirmationDialog("Delete this message?", isPresented: Binding(
                                get: { deletingUnsent == entry.id }, set: { if !$0 { deletingUnsent = nil } }),
                                titleVisibility: .visible) {
                                Button("Delete", role: .destructive) { gateway.deleteUnsent(entry.id) }
                                Button("Cancel", role: .cancel) {}
                            } message: {
                                Text("It's removed from this iPhone, and Lekora won't send it.")
                            }
                    }
                    if undelivered {
                        Button("Try Again") { Task { await gateway.sendAgain(entry.id) } }
                            .foregroundStyle(gateway.canSendAgain(entry.id) ? LK.Palette.accent : Color.secondary)
                            .disabled(!gateway.canSendAgain(entry.id))
                    }
                }
                .fontWeight(.semibold)
                .buttonStyle(LKUnsentButtonStyle())
            }
            .font(LK.Typography.caption)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private static func isUndelivered(_ entry: ChatEntry) -> Bool {
        switch entry.status {
        case .failed, .unconfirmed: return true
        default: return false
        }
    }

    /// Opens a photo or file in the file viewer (docs/file-viewer.md), with the message's other ones next to it.
    private func openFile(_ file: ChatFile, among files: [ChatFile]) {
        FilesToView(files, first: file, from: gateway)
            .open(in: $openedFiles, waiting: $openingFile, here: gateway.cachedFileURL(file) != nil) { error in
                toast = LKToast(text: "Couldn't open \(file.name): \(error.localizedDescription)")
            }
    }

    /// What else can be begun here: a file on its way doesn't open over it.
    private var elsewhere: [Bool] {
        let sheets = editingGroup != nil || showingSettings || showingPastChats || choosingModel || openedArtifact != nil || handsFree
        let picking = choosingPhotos || choosingFiles || takingPhoto || recorder.isRecording
        let questions = groupOffer != nil || workInTheWay != nil || deletingUnsent != nil || attachmentProblem != nil
        return [inputFocused, sheets, picking, questions]
    }

    /// Hands the attachments to the client, which keeps its own copies until the instance has them
    /// (docs/message-delivery.md). False: nothing was sent, and everything stays in the message bar.
    private func sendAttachments(with text: String, to chat: String) -> Bool {
        do {
            try gateway.sendFiles(attachments, text: text, to: chat)
        } catch {
            attachmentProblem = "Nothing was sent: \(error.localizedDescription)"
            return false
        }
        for item in attachments { try? FileManager.default.removeItem(at: item.url.deletingLastPathComponent()) }
        attachments = []
        return true
    }

    private func updateVisibility() {
        // Not read while locked: nobody has seen it.
        gateway.setChatVisible(isOnScreen && scenePhase == .active && !appLock.isLocked, open: isOnScreen)
    }

    private var unreadBadge: some View {
        Text("\(unreadOthers)")
            .font(LK.Typography.captionStrong)
            .contentTransition(.numericText(value: Double(unreadOthers)))
            .animation(LK.Motion.snap, value: unreadOthers)
            .foregroundStyle(LK.Palette.onAccent)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(LK.Palette.accent, in: Capsule())
            .fixedSize()
            .accessibilityLabel(unreadOthers == 1
                                ? "1 other agent with new messages"
                                : "\(unreadOthers) other agents with new messages")
    }

    // MARK: - Messages

    private var messageList: some View {
        ScrollView {
            LazyVStack(spacing: LK.Spacing.sm) {
                if hasEarlierChats {
                    allChatsPill
                } else if gateway.canLoadOlder(gateway.activeProfileId) {
                    // Older messages are on the host; they load when scrolling up near here.
                    ProgressView()
                        .opacity(gateway.loadingOlder.contains(gateway.activeProfileId) ? 1 : 0)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, LK.Spacing.sm)
                }
                // A new chat beside others still says hello, under the way to them.
                if messages.isEmpty, hasEarlierChats ? isEmptyNewChat : !gateway.canLoadOlder(gateway.activeProfileId) {
                    emptyState
                }
                let timeLines = LKTime.separatorIds(for: messages)
                let speakerLabels = self.speakerLabels
                ForEach(messages) { entry in
                    messageRow(entry, showsTime: timeLines.contains(entry.id), showsSpeaker: speakerLabels.contains(entry.id))
                    .id(entry.id)
                    // A new message rises in from its side (just fades with Reduce Motion).
                    .transition(reduceMotion ? .opacity : .asymmetric(
                        insertion: .scale(scale: 0.92, anchor: entry.role == .user ? .bottomTrailing : .bottomLeading)
                            .combined(with: .offset(y: 14))
                            .combined(with: .opacity),
                        removal: .opacity))
                }
                if showsTypingIndicator {
                    LKTypingIndicator(status: statusText, since: activity?.since)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.85, anchor: .leading).combined(with: .opacity))
                }
                noModelCard
            }
            // Only a new last message animates: older pages loading above, and a reply growing
            // as it streams, don't.
            .animation(LK.Motion.respecting(reduceMotion, LK.Motion.appear), value: messages.last?.id)
            .padding(.horizontal, LK.Spacing.lg)
            .padding(.vertical, LK.Spacing.md)
        }
        #if os(iOS)
        // Drag left to see every message's time; let go and they slide back (as in Messages).
        // Only leftward drags: swiping right still goes back to the agents list.
        .gesture(LKLeftwardPan(
            onChange: { distance in timeReveal = min(distance, Self.timeRevealWidth) },
            onEnd: { withAnimation(.spring(duration: 0.3)) { timeReveal = 0 } }))
        #endif
        .onScrollPhaseChange { _, phase in
            userIsScrolling = phase == .interacting || phase == .decelerating
        }
        // Follow the bottom EDGE, not a message id: the list measures bubbles lazily and
        // they change height while streaming, so scrolling to an id could stop short
        // (new reply out of view) or leave a gap above the message bar.
        .scrollPosition($scrollPosition)
        .defaultScrollAnchor(.bottom)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            // "At the bottom" = the visible area reaches the end of the content
            // (visibleRect already excludes the keyboard and message bar).
            geometry.visibleRect.maxY >= geometry.contentSize.height - Self.bottomSlack
        } action: { _, atBottom in
            isAtBottom = atBottom
        }
        .onScrollGeometryChange(for: TopEdge.self) { geometry in
            TopEdge(distance: geometry.visibleRect.minY,
                    fits: geometry.contentSize.height <= geometry.containerSize.height)
        } action: { old, new in
            // Scrolling up to the top, or a chat too short to scroll: fetch the page before.
            let reachedTop = userIsScrolling && new.distance < Self.loadOlderZone && new.distance < old.distance
            if reachedTop || new.fits {
                loadOlder()
            }
        }
        // A fresh list per agent, so switching opens that agent's chat at its newest message.
        .id(gateway.activeProfileId)
        #if os(iOS)
        .scrollDismissesKeyboard(.interactively)
        #endif
        .onChange(of: contentSignature) { _, _ in
            // New message, growing live reply, thinking bubble on/off: follow along, but
            // only if the reader is already at the bottom (never yank them out of history).
            if isAtBottom { scrollToBottom(animated: true) }
        }
        .animation(LK.Motion.respecting(reduceMotion, LK.Motion.snap), value: showsTypingIndicator)
        .onChange(of: inputFocused) { _, focused in
            // The keyboard shrinks the visible area: keep the newest message in view.
            if focused && isAtBottom { scrollToBottom(animated: true) }
        }
        .onChange(of: gateway.activeProfileId) { _, _ in
            isAtBottom = true
            scrollPosition = ScrollPosition(edge: .bottom)
        }
    }

    /// How far from the end still counts as "at the bottom".
    private static let bottomSlack: CGFloat = 80

    /// Changes whenever the bottom of the chat changes (not when older messages load above).
    private var contentSignature: String {
        "\(messages.last?.id ?? "")|\(messages.last?.text.count ?? 0)|\(showsTypingIndicator)|\((statusText ?? "").count)"
    }

    /// Where the top of the visible area is, and whether the whole chat fits on screen.
    private struct TopEdge: Equatable {
        var distance: CGFloat
        var fits: Bool
    }

    /// How close to the top scrolling up starts loading older messages.
    private static let loadOlderZone: CGFloat = 60

    /// Loads the page before the oldest message shown. The reader is at the top, so that
    /// message is put back at the top afterwards (the list would otherwise keep its distance
    /// from the top and jump to the new, older messages).
    private func loadOlder() {
        let profileId = gateway.activeProfileId
        guard !pageInFlight, gateway.canLoadOlder(profileId),
              !gateway.loadingOlder.contains(profileId),
              // Reached an earlier conversation: the current one is all here (the rest stays folded away).
              !allMessages.contains(where: isEarlier) else { return }
        pageInFlight = true
        Task {
            guard let page = await gateway.fetchOlderPage(profileId) else {
                pageInFlight = false
                return
            }
            // iOS ignores moving the list while a finger is on it: add the page once the
            // drag (and any coasting) has ended.
            while userIsScrolling {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            guard profileId == gateway.activeProfileId else {
                pageInFlight = false
                return
            }
            let anchor = messages.first?.id
            let keepPlace = !isAtBottom
            gateway.applyOlderPage(page, for: profileId)
            DispatchQueue.main.async {
                if keepPlace, let anchor {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    // Through the list's own position, so it isn't later reset to the
                    // "at the top" it held while the reader was scrolling.
                    withTransaction(transaction) {
                        scrollPosition.scrollTo(id: anchor, anchor: .top)
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { pageInFlight = false }
            }
        }
    }

    /// The "newest message" button. It often didn't move (owner, 2026-11-13): iOS ignores
    /// scrolling while the list is still coasting from a flick, and in a long chat the list only
    /// knows rough heights for bubbles it hasn't drawn, so one jump can stop short. So: stop the
    /// coasting, then jump to the end again until it really is at the bottom.
    private func jumpToNewest() {
        jumpTask?.cancel()
        jumpTask = Task { @MainActor in
            for attempt in 0..<6 {
                if attempt > 0 || userIsScrolling {
                    // A fresh position takes over from the coasting (and from a stale one).
                    scrollPosition = ScrollPosition(edge: .bottom)
                }
                if attempt == 0 {
                    withAnimation(.easeOut(duration: 0.25)) { scrollPosition.scrollTo(edge: .bottom) }
                } else {
                    scrollPosition.scrollTo(edge: .bottom)
                }
                try? await Task.sleep(nanoseconds: attempt == 0 ? 300_000_000 : 120_000_000)
                if Task.isCancelled || (isAtBottom && !userIsScrolling) { return }
            }
        }
    }

    private func scrollToBottom(animated: Bool) {
        // Wait one layout pass so the new content is measured before scrolling to the edge.
        DispatchQueue.main.async {
            if animated {
                withAnimation(.easeOut(duration: 0.2)) { scrollPosition.scrollTo(edge: .bottom) }
            } else {
                scrollPosition.scrollTo(edge: .bottom)
            }
        }
    }

    /// Earlier conversations with this agent, folded away (docs/chats.md), and its other live chats: a dot
    /// for one with something new, dots while one is working.
    private var allChatsPill: some View {
        let news = gateway.otherChatsWithNews(than: gateway.activeProfileId)
        let working = gateway.otherChatsWorking(than: gateway.activeProfileId)
        return Button { showingPastChats = true } label: {
            HStack(spacing: 6) {
                Label("All Chats", systemImage: "clock.arrow.circlepath")
                if news > 0 {
                    Circle().fill(LK.Palette.accent).frame(width: 8, height: 8)
                } else if working {
                    LKTypingDots()
                }
            }
            .font(LK.Typography.footnote.weight(.semibold))
            .padding(.horizontal, LK.Spacing.md)
            .padding(.vertical, 6)
            .background(LK.Surface.inset, in: Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
        .padding(.vertical, LK.Spacing.xs)
        .accessibilityValue(news > 0 ? "New messages in another chat" : working ? "Working in another chat" : "")
    }

    /// This agent can't answer yet, and how to fix that.
    @ViewBuilder
    private var noModelCard: some View {
        if group == nil, let agent = gateway.setupAgents[agentId], agent.readiness != .ready {
            SetupNoModelCard(agent: agent) { settingUpModel = agent }
                .disabled(!isConnected)
                .padding(.vertical, LK.Spacing.md)
        }
    }

    private var emptyState: some View {
        VStack(spacing: LK.Spacing.md) {
            Image(systemName: "bubble.left.and.text.bubble.right")
                .font(.system(size: LK.Size.heroIcon))
                .foregroundStyle(LK.Palette.accent.gradient)
            Text("Say hello to \(profileName)")
                .font(LK.Typography.headline)
            Text(group != nil
                 ? "Messages you send here go to everyone in \(profileName). Use @name to talk to one agent."
                 : "Messages you send here go to your agent on \(instanceName).")
                .font(LK.Typography.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.top, 80)
        .padding(.horizontal, LK.Spacing.xxl)
    }

    /// Answers from a card go to the host, for this chat's agent (docs/prompts.md).
    private func promptActions(for card: PromptCard) -> LKPromptActions {
        gateway.promptActions(for: card, in: gateway.activeProfileId)
    }

    private func delivery(for entry: ChatEntry) -> LKMessageBubble.Delivery {
        switch entry.status {
        case .sending: return isConnected ? .sending : .waiting
        case .sent, .unconfirmed: return .delivered  // unconfirmed: its own line says so (undeliveredActions)
        case .failed(let reason): return .failed(reason)
        case .streaming: return .streaming
        }
    }


    private func send() {
        guard canSend else { return }
        // @mentioning other agents in a one-to-one chat: ask about a group first (owner, 2026-11-20).
        if group == nil, attachments.isEmpty, isConnected {
            let others = gateway.profiles.filter { $0.profile_id != agentId }
            let mentioned = LKMentionMatcher.mentioned(in: draft, among: others)
            if !mentioned.isEmpty {
                groupOffer = mentioned
                return
            }
        }
        sendNow()
    }

    /// Starts (or reuses) the group of this agent and the ones mentioned, then sends the message there.
    private func startGroup(with members: [String]) {
        let text = draft
        let from = gateway.activeProfileId
        startingGroup = true
        Task {
            defer { startingGroup = false }
            do {
                let started = try await gateway.startGroup(from: from, with: members)
                draft = ""
                gateway.drafts[from] = nil
                gateway.switchToProfile(started.key)
                await gateway.sendMessage(text, to: started.key)
                openChat(started.key)
            } catch {
                attachmentProblem = error.localizedDescription
            }
        }
    }

    /// The view shows another chat now: what was written stays with the chat it was written for.
    private func swapDraft() {
        let now = gateway.activeProfileId
        guard let was = draftChat, was != now else { return }
        // The chat itself moved on: what's written went with it, and nothing goes back under the old one.
        if gateway.takeFollow(from: was, to: now) {
            draftChat = now
            draft = gateway.drafts[now] ?? ""
            composerID += 1
            attachments = gateway.draftAttachments[now] ?? []
            takeBackRecording()
            return
        }
        gateway.drafts[was] = draft.isEmpty ? nil : draft
        draftChat = now
        draft = gateway.drafts[now] ?? ""
        composerID += 1
        gateway.draftAttachments[was] = attachments.isEmpty ? nil : attachments
        attachments = gateway.draftAttachments[now] ?? []
        setRecordingAside(for: was) { takeBackRecording() }
    }

    private func sendNow() {
        guard canSend else { return }
        let chat = gateway.activeProfileId
        guard draftChat == nil || draftChat == chat else { return swapDraft() }
        let text = draft
        let onlyText = attachments.isEmpty
        if !onlyText, !sendAttachments(with: text, to: chat) { return }
        draft = ""
        gateway.drafts[chat] = nil
        // A fresh text box (see composerID), keeping the keyboard up.
        composerID += 1
        DispatchQueue.main.async { inputFocused = true; focusRequests += 1 }
        isAtBottom = true          // you just sent something: show it, and the reply
        scrollToBottom(animated: true)
        if onlyText { Task { await gateway.sendMessage(text, to: chat) } }
    }
}

/// Try Again and Delete under a message that isn't delivered: small words, but easy to hit.
private struct LKUnsentButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.vertical, LK.Spacing.sm)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.5 : 1)
    }
}

/// The newest reply as the chat screen sees it, for speaking it as it arrives.
struct SpeakableReply: Equatable {
    let id: String
    let text: String
    let final: Bool
}

/// The newest reply's spoken parts so far.
struct LiveParts: Equatable {
    let id: String
    let count: Int
    let done: Bool
}

/// A reply in voice mode: a voice note in the agent's Hermes voice (parts played one after the
/// other), its text as the transcript. While it's still arriving, it fills in as parts come.
struct SpokenReplyBubble: View {
    let entry: ChatEntry
    let parts: [ChatFile]
    let live: Bool
    let personality: Bool
    let problem: String?
    @ObservedObject var gateway: GatewayClient
    @ObservedObject var player: VoicePlayer
    @State private var details: VoiceDetails?
    @State private var loading = false

    private var shown: VoiceDetails {
        details ?? VoiceDetails(duration: max(Double(entry.text.split(separator: " ").count) / 2.6, 1),
                                waveform: Array(repeating: 0.25, count: 32))
    }

    private var note: String? {
        if player.failedId == entry.id { return "This iPhone couldn't play this audio." }
        return problem
    }

    /// What you hear: the reply's own text (the agent writes personality voice replies to be
    /// spoken). Older personality replies, from before, kept a separate spoken script.
    private var said: String {
        if personality {
            if let spoken = entry.spokenText, !spoken.isEmpty { return spoken }
            let live = gateway.liveScripts[entry.voiceKey ?? entry.id] ?? [:]
            if !live.isEmpty { return live.keys.sorted().compactMap { live[$0] }.joined(separator: " ") }
        }
        return SpeechText.clean(entry.text)
    }

    var body: some View {
        let said = said, written = personality ? SpeechText.clean(entry.text) : nil
        LKVoiceFollowing(player.currentId == entry.id ? player.position : nil) { progress in
            LKVoiceBubble(shown, fromUser: false, transcript: said,
                          isPlaying: player.currentId == entry.id && player.isPlaying,
                          progress: progress,
                          loading: loading || (parts.isEmpty && live),
                          fill: personality ? LKVoiceBubble.personalityColor : nil,
                          note: note, live: live,
                          written: written,
                          onToggle: toggle, onSeek: seek)
        }
            .task(id: "\(parts.count)|\(live)") { if !live { await measure() } }
    }

    private func localParts() async -> [URL]? {
        var urls: [URL] = []
        for part in parts {
            guard let url = try? await gateway.fileURL(for: part) else { return nil }
            urls.append(url)
        }
        return urls
    }

    /// Length and waveform from the audio itself, once it's all here.
    private func measure() async {
        guard !parts.isEmpty, let urls = await localParts() else { return }
        let measured = await Task.detached(priority: .utility) { () -> VoiceDetails in
            VoiceDetails(duration: urls.reduce(0) { $0 + VoicePlayer.lengthNonisolated(of: $1) },
                         waveform: VoiceWaveform.bars(of: urls))
        }.value
        details = measured
    }

    private func toggle() {
        guard !parts.isEmpty else { return }
        if player.currentId == entry.id {
            player.toggle(id: entry.id, urls: [])
            return
        }
        loading = true
        Task {
            defer { loading = false }
            guard let urls = await localParts() else { return }
            player.expectsMore = live
            player.play(id: entry.id, urls: urls, from: 0)
        }
    }

    private func seek(_ fraction: Double) {
        guard !parts.isEmpty else { return }
        Task {
            guard let urls = await localParts() else { return }
            player.seek(id: entry.id, urls: urls, to: fraction)
        }
    }
}


/// Each message's time, slid in from the right when the chat is dragged left (as in Messages):
/// every kind of message, not only text (owner, 2026-11-15: voice notes had none).
struct TimeReveal: ViewModifier {
    let date: Date?
    let reveal: CGFloat
    let width: CGFloat

    func body(content: Content) -> some View {
        content.overlay(alignment: .trailing) {
            if let date {
                Text(date.formatted(date: .omitted, time: .shortened))
                    .font(LK.Typography.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // fits the strip it slides into
                    .offset(x: width - reveal)
                    .opacity(reveal / width)
                    .accessibilityHidden(true)
            }
        }
    }
}
