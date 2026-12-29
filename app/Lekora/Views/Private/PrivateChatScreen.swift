import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

// A private chat. It looks like an ordinary one (the same bubbles, typing dots and message bar) but it is its own
// screen: it is handed only `PrivateClient` and `PrivateHost`, so nothing typed here can reach the ordinary send,
// drafts, cache or voice notes. What's typed lives in this view's state and goes with it. Voice works as it looks
// in an ordinary chat (a memo, voice replies, Listen, Call) but all on the iPhone (docs/private-voice.md).

/// Where a chat's calls stand among its messages: after the last one there was when the card now asking (or the
/// call now on) turned up. What's said later goes below, so the newest is never hidden behind the card.
struct PrivateCallSpot: Equatable {
    /// The card it was placed for.
    let card: String
    /// The `seq` of the message it stands after.
    let after: Int

    /// `current`: the card waiting or the call on, if any. It moves only for one it wasn't placed for.
    static func next(_ old: PrivateCallSpot?, current: String?, lastSeq: Int) -> PrivateCallSpot? {
        guard let current, current != old?.card else { return old }
        return PrivateCallSpot(card: current, after: lastSeq)
    }
}

struct PrivateChatScreen: View {
    @ObservedObject var client: PrivateClient
    let host: PrivateHost
    let chatId: String

    @State private var draft = ""
    @State private var attachments: [PrivatePicked] = []
    @State private var sending = false
    @FocusState private var inputFocused: Bool
    @State private var focusRequests = 0
    /// A fresh text box after each send, so the keyboard can't write the sent words back.
    @State private var composerID = 0
    @State private var scrollPosition = ScrollPosition(edge: .bottom)
    @State private var isAtBottom = true
    @State private var timeReveal: CGFloat = 0
    private static let timeRevealWidth: CGFloat = 72
    @State private var failure: String?
    @State private var toast: LKToast?
    @State private var choosingPhotos = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var choosingFiles = false
    @State private var takingPhoto = false
    @State private var opened: PrivateFile?
    @State private var renaming = false
    @State private var title = ""
    @State private var confirmingDelete = false
    @State private var settingUpCalls = false
    @State private var callSpot: PrivateCallSpot?
    /// The call screen is up.
    @State private var calling = false
    /// Speaking and hearing, all on the iPhone (docs/private-voice.md).
    @StateObject private var voice: PrivateVoice
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(client: PrivateClient, host: PrivateHost, chatId: String,
         voice: (@MainActor () -> PrivateVoice)? = nil) {
        self.client = client
        self.host = host
        self.chatId = chatId
        _voice = StateObject(wrappedValue: voice?() ?? PrivateVoice())
    }

    private var profileId: String { PrivateClient.profileId(of: chatId) }
    private var name: String { host.name(profileId) }
    private var thread: PrivateThread { client.thread(chatId) }
    private var info: PrivateAgentInfo? { client.agents[profileId] }
    /// This agent can't chat privately right now.
    private var paused: Bool { info?.available == false }
    private var working: Bool { thread.working }
    /// Deleted, here or on another phone.
    private var gone: Bool { client.loaded && client.chat(chatId) == nil && !client.isNew(chatId) }

    private var typed: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// Its agent has been deleted: to read only.
    private var readOnly: Bool { client.agentDeleted(chatId) }
    private var canSend: Bool { !readOnly && !paused && !sending && (!typed.isEmpty || !attachments.isEmpty) }
    private var spoken: Bool { client.spokenChats.contains(chatId) }
    private static let draftId = "voice-draft"

    /// For the ordinary speaker button: off, or plain voice. There's no personality voice here: it's made off the
    /// iPhone.
    private var replySettings: AgentVoiceSettings {
        var settings = host.voiceSettings(profileId)
        settings.speak = spoken ? "always" : "off"
        settings.style = "tts"
        return settings
    }

    var body: some View {
        messageList
            .overlay(alignment: .bottomTrailing) {
                if !isAtBottom {
                    Button {
                        withAnimation(.easeOut(duration: 0.25)) { scrollPosition.scrollTo(edge: .bottom) }
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 34, height: 34)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .padding(.trailing, LK.Spacing.lg)
                    .padding(.bottom, LK.Spacing.sm)
                    .accessibilityLabel("Newest message")
                }
            }
            .lkToast($toast, above: 12)
            .background(LK.Canvas.page.ignoresSafeArea())
            .safeAreaBar(edge: .bottom) { bar }
            .navigationTitle("")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .principal) { header }
                // As in an ordinary chat: Call, voice replies, everything else.
                ToolbarItem(placement: .primaryAction) {
                    Button { call() } label: { Image(systemName: "phone") }
                        .disabled(readOnly || paused || voice.machine.kind == .memo)
                        .accessibilityLabel("Call")
                        .accessibilityHint("Starts a hands-free call with \(name)")
                }
                ToolbarItem(placement: .primaryAction) {
                    ChatVoiceButton(settings: replySettings, ready: !readOnly, hasHermesVoice: false,
                                    choose: setVoiceReplies, hint: "Replies are read aloud on this iPhone")
                }
                ToolbarItem(placement: .primaryAction) { menu }
            }
            .task { await load() }
            // Voice hears the replies that arrive, and stops the moment Private locks or this chat goes.
            .onReceive(client.arrivals) { heard($0) }
            .onChange(of: client.unlocked) { _, unlocked in if !unlocked { voice.lock() } }
            .onAppear { prepareVoice() }
            // Not for the call screen going up over this one.
            .onDisappear { if !calling || !client.unlocked { voice.leave() } }
            .onChange(of: gone) { _, gone in if gone { dismiss() } }
            .onChange(of: readOnly) { _, readOnly in
                guard readOnly else { return }
                calling = false
                voice.end()
                voice.discardMemo()
                inputFocused = false
            }
            .photosPicker(isPresented: $choosingPhotos, selection: $photos,
                          maxSelectionCount: max(10 - attachments.count, 1), matching: .images)
            .onChange(of: photos) { _, items in
                guard !items.isEmpty else { return }
                photos = []
                Task {
                    for (index, item) in items.enumerated() {
                        do { attach(try await PrivatePicked.photo(item, index: index)) }
                        catch { toast = LKToast(text: PrivatePicked.words(error)) }
                    }
                }
            }
            .choosingFiles(isPresented: $choosingFiles) { result in
                guard case .success(let urls) = result else { return }
                for url in urls {
                    do { attach(try PrivatePicked.file(url)) }
                    catch { toast = LKToast(text: PrivatePicked.words(error)) }
                }
            }
            #if os(iOS)
            .fullScreenCover(isPresented: $takingPhoto) {
                CameraPicker { image in
                    do { attach(try PrivatePicked.camera(image)) }
                    catch { toast = LKToast(text: PrivatePicked.words(error)) }
                }
                .ignoresSafeArea()
            }
            .fullScreenCover(isPresented: $calling) { callScreen }
            #else
            .sheet(isPresented: $calling) { callScreen }
            #endif
            .sheet(item: $opened) { PrivateFileViewer(client: client, file: $0) }
            .sheet(isPresented: $settingUpCalls) {
                PrivateCallSetupSheet(model: client.calls, profileId: profileId, agentName: name)
            }
            .alert("Rename Chat", isPresented: $renaming) {
                TextField("Name", text: $title).privateTyping()
                Button("Save") { rename() }
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog("Delete this chat?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                Button("Delete Chat", role: .destructive) { delete() }
            } message: {
                Text("It’s erased for good.")
            }
    }

    // MARK: - The top

    private var header: some View {
        HStack(spacing: LK.Spacing.sm) {
            LKAgentAvatar(id: profileId, palette: host.palette(profileId), size: 28, working: working)
            VStack(alignment: .leading, spacing: 0) {
                Text(name).font(LK.Typography.headline).lineLimit(1)
                HStack(spacing: 3) {
                    Image(systemName: "lock.fill").imageScale(.small)
                    Text("Private")
                }
                .font(LK.Typography.caption)
                .foregroundStyle(.secondary)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // the bar's height is fixed
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name), private chat")
    }

    private var menu: some View {
        Menu {
            Button("Rename", systemImage: "pencil") {
                title = client.chat(chatId)?.title ?? ""
                renaming = true
            }
            .disabled(client.chat(chatId) == nil)
            if client.capabilities.contains("calls"), !readOnly {
                Button("Private Calls…", systemImage: "phone") { settingUpCalls = true }
            }
            Button("Delete Chat…", systemImage: "trash", role: .destructive) { confirmingDelete = true }
                .disabled(client.chat(chatId) == nil)
        } label: {
            Label("More", systemImage: "ellipsis")
        }
        .menuOrder(.fixed)
    }

    // MARK: - Messages

    private var messageList: some View {
        ScrollView {
            LazyVStack(spacing: LK.Spacing.sm) {
                if thread.more {
                    Button { earlier() } label: {
                        Label("Earlier Messages", systemImage: "clock.arrow.circlepath")
                            .font(LK.Typography.footnote.weight(.semibold))
                            .padding(.horizontal, LK.Spacing.md)
                            .padding(.vertical, 6)
                            .background(LK.Surface.inset, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, LK.Spacing.xs)
                }
                if thread.messages.isEmpty, thread.pending.isEmpty {
                    if thread.loaded || client.isNew(chatId) {
                        emptyState
                    } else if let failure {
                        LKEmpty.failed("Couldn’t Load This Chat", failure) { Task { await load() } }
                    } else {
                        LKLoading()
                    }
                } else if !thread.more {
                    LKSystemNotice(PrivateWords.intro)
                }
                notes
                let timeLines = separators
                let calls = callSpot?.after ?? Int.max
                ForEach(thread.messages.filter { $0.seq <= calls }) { message in
                    row(message, showsTime: timeLines.contains(message.id))
                }
                // A call waiting for Allow, or one being made. It scrolls with the conversation; a card that
                // moves can't be allowed for a second (`PrivateCardView`).
                if client.capabilities.contains("calls") {
                    PrivateCallPanel(model: client.calls, chatId: chatId, agentName: name)
                        .padding(.top, callSpot == nil ? -LK.Spacing.sm : 0)  // no gap for nothing
                }
                ForEach(thread.messages.filter { $0.seq > calls }) { message in
                    row(message, showsTime: timeLines.contains(message.id))
                }
                ForEach(thread.pending) { pending($0) }
                if let writing = thread.draft, !writing.text.isEmpty {
                    LKMessageBubble(writing.text, from: .agent, delivery: .streaming)
                        .offset(x: -timeReveal)
                } else if working {
                    LKTypingIndicator()
                }
            }
            .animation(LK.Motion.respecting(reduceMotion, LK.Motion.appear), value: thread.messages.last?.id)
            .padding(.horizontal, LK.Spacing.lg)
            .padding(.vertical, LK.Spacing.md)
        }
        #if os(iOS)
        // Drag left to see every message's time, as in an ordinary chat.
        .gesture(LKLeftwardPan(
            onChange: { distance in timeReveal = min(distance, Self.timeRevealWidth) },
            onEnd: { withAnimation(.spring(duration: 0.3)) { timeReveal = 0 } }))
        .scrollDismissesKeyboard(.interactively)
        #endif
        .scrollPosition($scrollPosition)
        .defaultScrollAnchor(.bottom)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.visibleRect.maxY >= geometry.contentSize.height - 80
        } action: { _, atBottom in
            isAtBottom = atBottom
        }
        .onChange(of: newest) { _, _ in
            if isAtBottom { toBottom() }
        }
        // Placed once the history is here, and again for each new card.
        .onReceive(client.calls.objectWillChange.receive(on: DispatchQueue.main)) { _ in placeCalls() }
        .onChange(of: thread.loaded, initial: true) { _, _ in placeCalls() }
        .onChange(of: inputFocused) { _, focused in
            if focused && isAtBottom { toBottom() }
        }
    }

    private func placeCalls() {
        guard thread.loaded || client.isNew(chatId) else { return }
        let waiting = PrivateCallQueue(cards: client.calls.cards[chatId] ?? [], closed: client.calls.closed, now: Date()).waiting
        callSpot = PrivateCallSpot.next(callSpot, current: waiting?.card_id ?? client.calls.live[chatId]?.first?.card_id,
                                        lastSeq: thread.messages.last?.seq ?? 0)
    }

    /// Changes whenever the bottom of the chat does.
    private var newest: String {
        "\(thread.messages.last?.seq ?? 0)|\(thread.pending.count)|\(thread.draft?.text.count ?? 0)|\(working)"
    }

    private func toBottom() {
        DispatchQueue.main.async {
            withAnimation(.easeOut(duration: 0.2)) { scrollPosition.scrollTo(edge: .bottom) }
        }
    }

    /// Messages with a time line above: the first, and any more than 15 minutes after the one before.
    private var separators: Set<PrivateMessage.ID> {
        var ids: Set<PrivateMessage.ID> = []
        var previous: Date?
        for message in thread.messages {
            guard let date = message.date else { continue }
            if previous == nil || date.timeIntervalSince(previous!) > 15 * 60 { ids.insert(message.id) }
            previous = date
        }
        return ids
    }

    /// What this agent can't do privately, said quietly.
    @ViewBuilder
    private var notes: some View {
        if let info, !readOnly {
            if !info.available {
                LKNotice(.warning, info.reason.isEmpty ? "Private chats are paused until Lekora is updated." : info.reason)
            } else {
                if !info.memory_note.isEmpty { LKSystemNotice(info.memory_note) }
                if !info.lookup, !info.lookup_reason.isEmpty { LKSystemNotice(info.lookup_reason) }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: LK.Spacing.md) {
            Image(systemName: "lock.circle")
                .font(.system(size: LK.Size.heroIcon))
                .foregroundStyle(LK.Palette.accent.gradient)
                .accessibilityHidden(true)
            Text("A private chat with \(name)")
                .font(LK.Typography.headline)
                .multilineTextAlignment(.center)
            Text(PrivateWords.intro)
                .font(LK.Typography.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.top, 80)
        .padding(.horizontal, LK.Spacing.xl)
    }

    @ViewBuilder
    private func row(_ message: PrivateMessage, showsTime: Bool) -> some View {
        if showsTime, let date = message.date { LKTimeSeparator(date) }
        if message.isNotice {
            LKSystemNotice(message.text)
        } else {
            if let files = message.files, !files.isEmpty {
                fileCards(files, fromUser: message.isUser)
                    .modifier(TimeReveal(date: message.date, reveal: timeReveal, width: Self.timeRevealWidth))
            }
            if message.isUser, let note = message.voice {
                PrivateKeptMemoBubble(client: client, note: note, words: message.text,
                                      id: message.client_id ?? "memo-\(message.seq)", player: voice.player)
                    .offset(x: -timeReveal)
                    .modifier(TimeReveal(date: message.date, reveal: timeReveal, width: Self.timeRevealWidth))
            } else if message.isUser, let id = message.client_id, let memo = client.memos[id] {
                PrivateMemoBubble(memo: memo, id: id, player: voice.player)
                    .offset(x: -timeReveal)
                    .modifier(TimeReveal(date: message.date, reveal: timeReveal, width: Self.timeRevealWidth))
            } else if !message.text.isEmpty {
                LKMessageBubble(message.text, from: message.isUser ? .user : .agent,
                                readAloud: message.isUser ? nil : { readAloud(message) })
                    .offset(x: -timeReveal)
                    // Listen, where an ordinary chat has it.
                    .overlay(alignment: .bottomLeading) {
                        if !message.isUser {
                            LKListenButton(speaking: voice.machine.speakingId == String(message.seq)) {
                                readAloud(message)
                            }
                            .padding(.leading, LK.Spacing.xs)
                            .offset(x: -timeReveal, y: 26)
                        }
                    }
                    .padding(.bottom, message.isUser ? 0 : 22)
                    .modifier(TimeReveal(date: message.date, reveal: timeReveal, width: Self.timeRevealWidth))
            }
        }
    }

    /// The same file cards as an ordinary chat's. A photo is drawn from memory: nothing is kept on the phone.
    private func fileCards(_ files: [PrivateFile], fromUser: Bool) -> some View {
        let file = { (card: ChatFile) in files.first { $0.file_id == card.file_id } }
        return LKMessageFiles(
            files.map { ChatFile(file_id: $0.file_id, name: $0.name, mime: $0.mime, size: $0.size, kind: $0.kind) },
            fromUser: fromUser, load: { _ in nil },
            data: { card in
                guard let wanted = file(card) else { return nil }
                return try? await client.data(for: wanted)
            },
            open: { opened = file($0) })
            .offset(x: -timeReveal)
    }

    @ViewBuilder
    private func pending(_ message: PrivateOutgoing) -> some View {
        if !message.files.isEmpty { fileCards(message.files, fromUser: true) }
        if let memo = client.memos[message.client_id] {
            PrivateMemoBubble(memo: memo, id: message.client_id, player: voice.player)
            if let failure = message.failure {
                Label("Not delivered: \(failure)", systemImage: "exclamationmark.circle")
                    .font(LK.Typography.caption).foregroundStyle(LK.Palette.danger)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        } else if !message.text.isEmpty {
            LKMessageBubble(message.text, from: .user,
                            delivery: message.failure.map { .failed($0) } ?? .sending)
        } else if let failure = message.failure {
            Label("Not delivered: \(failure)", systemImage: "exclamationmark.circle")
                .font(LK.Typography.caption).foregroundStyle(LK.Palette.danger)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        if message.failure != nil {
            HStack(spacing: LK.Spacing.lg) {
                Button("Delete") { client.discard(message.client_id, in: chatId) }
                    .foregroundStyle(.secondary)
                if !readOnly {
                    Button("Try Again") { retry(message.client_id) }
                        .foregroundStyle(LK.Palette.accent)
                }
            }
            .font(LK.Typography.caption.weight(.semibold))
            .buttonStyle(.plain)
            .padding(.vertical, LK.Spacing.xs)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    // MARK: - The message bar

    @ViewBuilder
    private var bar: some View {
        if readOnly {
            LKNotice(.info, "This agent has been deleted. You can still read this chat.")
                .padding(.horizontal, LK.Spacing.lg)
                .padding(.vertical, LK.Spacing.sm)
        } else {
            composer
        }
    }

    private var composer: some View {
        VStack(spacing: LK.Spacing.sm) {
            if sending, !attachments.isEmpty {
                LKNotice(.progress, "Sending your files…")
                    .padding(.horizontal, LK.Spacing.lg)
            }
            if !attachments.isEmpty { strip }
            PrivateVoiceNotice(voice: voice)
            LKComposer("Message \(name)", text: $draft, canSend: canSend, focus: $inputFocused,
                       accessory: AnyView(attachMenu), replacement: voiceBar, replacementID: voiceStage,
                       action: action, focusRequest: focusRequests, onSend: send)
                .id(composerID)
                .disabled(paused)
                .animation(.spring(duration: 0.42, bounce: 0.22), value: voiceStage)
                // Haptics: recording started, stopped, and sent or thrown away.
                .sensoryFeedback(.impact(weight: .medium), trigger: recording) { _, now in now }
                .sensoryFeedback(.impact(weight: .light), trigger: voice.memo == nil) { was, _ in !was }
        }
    }

    private var recording: Bool { voice.machine.phase == .recording }

    /// idle / recording / review, for the bar's animation.
    private var voiceStage: String {
        if recording { return "recording" }
        return voice.memo != nil ? "review" : "idle"
    }

    /// While recording, and while a recorded memo waits to be sent, the whole bar is the memo, as in an ordinary
    /// chat.
    private var voiceBar: AnyView? {
        if recording {
            return AnyView(LKRecordingNow(meter: voice.meter) { voice.done() })
        }
        if let memo = voice.memo {
            return AnyView(PrivateMemoDraft(voice: voice, player: voice.player, memo: memo, id: Self.draftId,
                                            recordMore: record, send: sendMemo))
        }
        if voice.machine.phase == .finishing {
            return AnyView(ProgressView().frame(maxWidth: .infinity, minHeight: 44))
        }
        return nil
    }

    /// Stop while the agent works, the microphone while there's nothing typed, else Send.
    private var action: AnyView? {
        guard typed.isEmpty, attachments.isEmpty else { return nil }
        if working { return AnyView(stopButton) }
        if voice.machine.isActive { return nil }
        return AnyView(LKFieldMicButton(action: record))
    }

    private var stopButton: some View {
        Button { stop() } label: {
            Image(systemName: "stop.fill")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(LK.Palette.onAccent)
                .frame(width: 32, height: 32)
                .background(LK.Palette.accent, in: Circle())
        }
        .buttonStyle(.lkPressable)
        .accessibilityLabel("Stop")
    }

    private var attachMenu: some View {
        Menu {
            Button("Photo Library", systemImage: "photo.on.rectangle") { choosingPhotos = true }
            #if os(iOS)
            if CameraPicker.isAvailable {
                Button("Take Photo", systemImage: "camera") { takingPhoto = true }
            }
            #endif
            ChooseFilesButton { choosingFiles = true }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 18, weight: .semibold))
                .frame(width: 30, height: 30)
        }
        .menuOrder(.fixed)
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .disabled(paused || attachments.count >= 10)
        .accessibilityLabel("Add photos or files")
    }

    private var strip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: LK.Spacing.sm) {
                ForEach(attachments) { item in
                    HStack(spacing: 6) {
                        Image(systemName: item.isImage ? "photo" : "doc")
                        Text(item.name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 160)
                        Button {
                            attachments.removeAll { $0.id == item.id }
                        } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                .frame(width: 30, height: 30)
                        }
                        .buttonStyle(.plain)
                        .disabled(sending)
                        .accessibilityLabel("Remove \(item.name)")
                    }
                    .font(LK.Typography.footnote.weight(.semibold))
                    .padding(.leading, 12)
                    .padding(.trailing, 4)
                    .padding(.vertical, 4)
                    .glassEffect(LK.Glass.bar, in: Capsule())
                }
            }
            .padding(.horizontal, LK.Spacing.lg)
        }
    }

    // MARK: - Voice

    private func record() {
        prepareVoice()
        voice.record()
    }

    /// The agent gets the memo's words. Its recording is kept with the chat, encrypted, to be played back.
    private func sendMemo() {
        guard !readOnly, !paused, let memo = voice.takeMemo() else { return }
        let id = UUID().uuidString.lowercased()
        client.keep(memo, for: id)
        isAtBottom = true
        toBottom()
        Task {
            do { try await client.send(chatId, text: memo.words, id: id) }
            catch {
                // Kept in the chat with Try Again; refused outright, its words go to the message box.
                guard client.unlocked, !client.thread(chatId).pending.contains(where: { $0.client_id == id })
                else { return }
                draft = draft.isEmpty ? memo.words : draft + " " + memo.words
                toast = LKToast(text: PrivateWords.reason(error))
            }
        }
    }

    private func call() {
        inputFocused = false
        voice.player.stop()
        voice.hush()
        prepareVoice()
        calling = true
    }

    private var callScreen: some View {
        PrivateCallView(voice: voice, agentId: profileId, agentName: name, palette: host.palette(profileId))
    }

    private func setVoiceReplies(_ style: String?) {
        if style == nil {
            client.spokenChats.remove(chatId)
            voice.hush()
        } else {
            client.spokenChats.insert(chatId)
        }
    }

    /// The same reply again stops the reading.
    private func readAloud(_ message: PrivateMessage) {
        prepareVoice()
        voice.toggleRead(id: String(message.seq), text: message.text)
    }

    private func prepareVoice() {
        voice.settings = host.voiceSettings(profileId)
        voice.onText = { words in
            draft = draft.isEmpty ? words : draft + " " + words
        }
        // The private way only: nothing spoken here can reach the ordinary send or become a voice note.
        voice.send = { [client, chatId] words in
            do {
                try await client.send(chatId, text: words)
                return true
            } catch {
                // Locked: the room is closing, and there's nothing to say.
                guard client.unlocked else { return true }
                // The words go back to the message box, so no second copy waits in the chat.
                if let failed = client.thread(chatId).pending.last(where: { $0.text == words && $0.failure != nil }) {
                    client.discard(failed.client_id, in: chatId)
                }
                return false
            }
        }
    }

    private func heard(_ message: PrivateMessage) {
        guard message.chat_id == chatId else { return }
        if message.isNotice {
            voice.replyFailed()
        } else {
            voice.replyArrived(id: String(message.seq), text: message.text)
            guard spoken, !message.isUser, !message.text.isEmpty else { return }
            prepareVoice()
            voice.speakReply(id: String(message.seq), text: message.text)
        }
    }

    // MARK: - What happens

    private func attach(_ item: PrivatePicked) {
        guard attachments.count < 10 else {
            toast = LKToast(text: "Up to 10 photos or files per message.")
            return
        }
        attachments.append(item)
    }

    private func load() async {
        failure = nil
        if info == nil { _ = try? await client.agent(profileId) }
        do {
            try await client.open(chatId)
        } catch {
            guard !Task.isCancelled else { return }
            failure = PrivateWords.reason(error)
        }
    }

    private func earlier() {
        Task {
            do { try await client.loadEarlier(chatId) }
            catch { toast = LKToast(text: PrivateWords.reason(error)) }
        }
    }

    private func send() {
        guard canSend else { return }
        let text = typed
        let files = attachments
        draft = ""
        composerID += 1
        DispatchQueue.main.async { inputFocused = true; focusRequests += 1 }
        isAtBottom = true
        toBottom()
        sending = true
        Task {
            defer { sending = false }
            var uploaded: [PrivateFile] = []
            do {
                for item in files {
                    uploaded.append(try await client.upload(item.data, name: item.name, mime: item.mime, toChat: chatId))
                }
                attachments.removeAll { item in files.contains { $0.id == item.id } }
                try await client.send(chatId, text: text, files: uploaded)
            } catch {
                guard client.unlocked else { return }  // locked: the room is closing
                // Kept in the chat with Try Again; otherwise it goes back into the bar.
                if !client.thread(chatId).pending.contains(where: { $0.text == text && $0.failure != nil }) {
                    if draft.isEmpty { draft = text }
                    if attachments.isEmpty { attachments = files }
                    toast = LKToast(text: PrivateWords.reason(error))
                }
            }
        }
    }

    private func retry(_ clientId: String) {
        Task {
            do { try await client.retry(clientId, in: chatId) }
            catch { toast = LKToast(text: PrivateWords.reason(error)) }
        }
    }

    private func stop() {
        Task {
            do { try await client.stop(chatId) }
            catch { toast = LKToast(text: PrivateWords.reason(error)) }
        }
    }

    private func rename() {
        let words = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
        guard !words.isEmpty else { return }
        Task {
            do { try await client.rename(chatId, to: words) }
            catch { toast = LKToast(text: PrivateWords.reason(error)) }
        }
    }

    private func delete() {
        Task {
            do { try await client.delete(chatId) }  // `gone` leaves the screen
            catch { toast = LKToast(text: PrivateWords.reason(error)) }
            if client.chat(chatId) == nil { dismiss() }
        }
    }
}

/// A sent voice memo, in the ordinary voice bubble: its recording is fetched into memory when first played.
private struct PrivateKeptMemoBubble: View {
    let client: PrivateClient
    let note: PrivateVoiceNote
    let words: String
    let id: String
    @ObservedObject var player: VoicePlayer
    @State private var loading: Task<Void, Never>?
    @State private var failed = false

    var body: some View {
        LKVoiceFollowing(player.currentId == id ? player.position : nil) { progress in
            LKVoiceBubble(note.details, fromUser: true, transcript: nil,
                          isPlaying: player.currentId == id && player.isPlaying, progress: progress,
                          loading: loading != nil, note: problem,
                          onToggle: { withSound { player.toggle(id: id, data: $0) } },
                          onSeek: { place in withSound { player.seek(id: id, data: $0, to: place) } })
        }
        .modifier(LKCopyMenu(words, copyLabel: "Copy Transcript"))
        // Leaving the chat must not start it playing afterwards.
        .onDisappear {
            loading?.cancel()
            loading = nil
        }
    }

    private var problem: String? {
        if player.failedId == id { return "This iPhone can’t play it" }
        return failed ? "Couldn’t load it. Tap to try again." : nil
    }

    private func withSound(_ use: @escaping (Data) -> Void) {
        failed = false
        if let kept = client.keptRecording(note) { return use(kept) }
        guard loading == nil else { return }
        loading = Task {
            do {
                let sound = try await client.recording(note)
                guard !Task.isCancelled else { return }
                use(sound)
            } catch {
                guard !Task.isCancelled else { return }
                failed = client.unlocked
            }
            loading = nil
        }
    }
}

/// A voice memo still on its way (or one the instance couldn't keep), played from this phone's memory.
private struct PrivateMemoBubble: View {
    let memo: PrivateMemo
    let id: String
    @ObservedObject var player: VoicePlayer

    var body: some View {
        LKVoiceFollowing(player.currentId == id ? player.position : nil) { progress in
            LKVoiceBubble(memo.details, fromUser: true, transcript: nil,
                          isPlaying: player.currentId == id && player.isPlaying, progress: progress,
                          onToggle: { player.toggle(id: id, data: memo.wav()) },
                          onSeek: { player.seek(id: id, data: memo.wav(), to: $0) })
        }
        .modifier(LKCopyMenu(memo.words, copyLabel: "Copy Transcript"))
    }
}

/// A recorded memo waiting to go, in the ordinary review bar.
private struct PrivateMemoDraft: View {
    @ObservedObject var voice: PrivateVoice
    @ObservedObject var player: VoicePlayer
    let memo: PrivateMemo
    let id: String
    let recordMore: () -> Void
    let send: () -> Void

    var body: some View {
        LKVoiceFollowing(player.currentId == id ? player.position : nil) { progress in
            LKVoiceDraftBar(duration: memo.duration, waveform: memo.waveform,
                            isPlaying: player.currentId == id && player.isPlaying, progress: progress,
                            busy: voice.machine.kind == .memo,
                            onDiscard: { voice.discardMemo() },
                            onToggle: { player.toggle(id: id, data: memo.wav()) },
                            onSeek: { player.seek(id: id, data: memo.wav(), to: $0) },
                            onRecordMore: recordMore, onSend: send)
        }
    }
}
