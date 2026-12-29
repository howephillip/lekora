import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

// A private chat. It looks like an ordinary one (the same bubbles, typing dots and message bar) but it is its own
// screen: it is handed only `PrivateClient` and `PrivateHost`, so nothing typed here can reach the ordinary send,
// drafts, cache or voice notes. What's typed lives in this view's state and goes with it.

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
                // Where an ordinary chat has Call: talking hands-free.
                ToolbarItem(placement: .primaryAction) {
                    Button { talk() } label: { Image(systemName: "phone") }
                        .disabled(readOnly || paused || voice.machine.isActive)
                        .accessibilityLabel("Talk")
                        .accessibilityHint("Talk hands-free: your words are sent when you pause")
                }
                ToolbarItem(placement: .primaryAction) { menu }
            }
            .task { await load() }
            // Voice hears the replies that arrive, and stops the moment Private locks or this chat goes.
            .onReceive(client.arrivals) { heard($0) }
            .onChange(of: client.unlocked) { _, unlocked in if !unlocked { voice.lock() } }
            .onAppear { prepareVoice() }
            .onDisappear { voice.leave() }
            .onChange(of: gone) { _, gone in if gone { dismiss() } }
            .onChange(of: readOnly) { _, readOnly in
                guard readOnly else { return }
                voice.end()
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
            .fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.item],
                          allowsMultipleSelection: true) { result in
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
                fileChips(files, fromUser: message.isUser)
            }
            if !message.text.isEmpty {
                LKMessageBubble(message.text, from: message.isUser ? .user : .agent,
                                readAloud: message.isUser ? nil : { readAloud(message) })
                    .offset(x: -timeReveal)
                    .modifier(TimeReveal(date: message.date, reveal: timeReveal, width: Self.timeRevealWidth))
            }
        }
    }

    private func fileChips(_ files: [PrivateFile], fromUser: Bool) -> some View {
        VStack(alignment: fromUser ? .trailing : .leading, spacing: LK.Spacing.xs) {
            ForEach(files) { file in
                Button { opened = file } label: {
                    HStack(spacing: LK.Spacing.sm) {
                        Image(systemName: file.isImage ? "photo" : "doc")
                        Text(file.name).lineLimit(1).truncationMode(.middle)
                    }
                    .font(LK.Typography.subheadline.weight(.semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(LK.Surface.inset, in: RoundedRectangle(cornerRadius: LK.Radius.bubble, style: .continuous))
                }
                .buttonStyle(.lkPressable)
                .accessibilityLabel("File, \(file.name)")
                .accessibilityHint("Opens it")
            }
        }
        .padding(fromUser ? .leading : .trailing, LK.Size.bubbleSideMargin)
        .frame(maxWidth: .infinity, alignment: fromUser ? .trailing : .leading)
        .offset(x: -timeReveal)
    }

    @ViewBuilder
    private func pending(_ message: PrivateOutgoing) -> some View {
        if !message.files.isEmpty { fileChips(message.files, fromUser: true) }
        if !message.text.isEmpty {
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
            PrivateVoiceBar(voice: voice)
                .padding(.horizontal, LK.Spacing.lg)
            LKComposer("Message \(name)", text: $draft, canSend: canSend, focus: $inputFocused,
                       accessory: AnyView(attachMenu), action: action, focusRequest: focusRequests, onSend: send)
                .id(composerID)
                .disabled(paused)
        }
    }

    /// Stop while the agent works, the microphone while there's nothing typed, else Send.
    private var action: AnyView? {
        guard typed.isEmpty, attachments.isEmpty else { return nil }
        if working { return AnyView(stopButton) }
        if voice.machine.isActive { return nil }
        // Held as in an ordinary chat, but it types what you say: no recording is made.
        return AnyView(LKFieldMicButton(label: "Dictate", hint: "Hold briefly, then speak", action: dictate))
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
            Button("Choose Files", systemImage: "folder") { choosingFiles = true }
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

    private func dictate() {
        prepareVoice()
        voice.dictate()
    }

    private func talk() {
        inputFocused = false
        prepareVoice()
        voice.converse()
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
