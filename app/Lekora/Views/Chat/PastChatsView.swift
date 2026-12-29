import SwiftUI

/// All Chats (docs/chats.md, docs/continuity.md): an agent's conversations from every app (Lekora,
/// Desktop, Terminal, …) as Hermes keeps them, as Home's cards, by day, with their own search. Automated
/// runs stay hidden. Sorted by Newest (by day), Most Messages or Highest Cost (one list, with the count or
/// the cost on each card). One can be read here, continued (Hermes' own /resume), which makes it the Lekora
/// chat, deleted (swipe left) or renamed (swipe right); both are in press and hold too.
struct PastChatsView: View {
    @ObservedObject var gateway: GatewayClient
    let profileId: String
    let agentName: String
    /// Opened on its own (from the chat), not pushed from Chat Settings.
    var standalone = false
    /// From Home: the current chat opens the agent's Lekora chat instead of being read here.
    var openCurrent: (() -> Void)? = nil
    /// After Continue Here (default: close this list).
    var continued: (() -> Void)? = nil
    /// With several chats per agent: the tapped chat is the one on show now (default: close this list).
    var showLive: (() -> Void)? = nil
    /// A past chat on its way to becoming a live one.
    @State private var opening = false
    @State private var onScreen = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pager = ChatPager()
    @State private var loaded = false
    @State private var loadingMore = false
    /// The next page didn't come: a button instead of the spinner.
    @State private var moreFailed = false
    @State private var failure: (asked: Asked, words: String)?
    @State private var query = ""
    /// What the list on screen was asked for.
    @State private var shownFor: Asked?
    /// Goes up with every first page, so a next page asked for before it isn't added after it.
    @State private var round = 0
    @State private var opened: ChatSessionInfo?
    /// Continued a chat: this list goes too, once the chat over it has.
    @State private var closing = false
    @State private var pendingDelete: ChatSessionInfo?
    @State private var pendingRename: ChatSessionInfo?
    @State private var addingToProject: ProjectChatTarget?
    @State private var toast: LKToast?
    @State private var deleted = 0
    @AppStorage("chatSort") private var sortChoice = ChatSort.recent.rawValue

    private var searchText: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var sort: ChatSort { ChatSort(rawValue: sortChoice) ?? .recent }
    /// Searching is always newest first (the host orders matches by time).
    private var shownSort: ChatSort { searchText.isEmpty ? sort : .recent }
    private var asked: Asked { Asked(words: searchText, sort: shownSort) }
    private struct Asked: Hashable { let words: String; let sort: ChatSort }
    /// The list on screen is still the one from before the last search or order.
    private var waiting: Bool { shownFor != asked }
    private var connected: Bool {
        if case .connected = gateway.state { return true }
        return false
    }

    var body: some View {
        content
            .background(LK.Canvas.page.ignoresSafeArea())
            .navigationTitle("All Chats")
            .navigationSubtitle(agentName)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if standalone {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
            }
            .navigationDestination(isPresented: Binding(get: { opened != nil }, set: { if !$0 { opened = nil } })) {
                if let opened {
                    ChatReaderView(gateway: gateway, profileId: profileId, agentName: agentName, chat: opened) {
                        if let continued { continued() } else { close() }
                    }
                }
            }
            .onAppear { if closing { dismiss() } }
            .task(id: asked) {
                // Coming back from a chat keeps the list where it was.
                guard shownFor != asked else { return }
                // A moment after typing stops (straight away the first time, and for another order).
                if let shownFor, shownFor.words != searchText {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
                guard !Task.isCancelled else { return }
                await load(reset: true)
            }
            .onChange(of: connected) { _, now in
                guard now else { return }
                if waiting || pager.chats.isEmpty {
                    failure = nil
                    Task { await load(reset: true) }
                } else if moreFailed {
                    Task { await load(reset: false) }
                }
            }
            .onChange(of: gateway.currentChat[profileId]) { _, now in
                // Continued a chat and gone back here meanwhile: "Current" moves to it.
                if let now, loaded, now != pager.current { Task { await load(reset: true) } }
            }
            .onChange(of: gateway.deletedChats) { _, _ in
                pager.remove { gateway.isDeleted($0) }
            }
            .deletingChats($pendingDelete, gateway: { _ in gateway }, profileId: profileId) { chat in
                pager.remove { $0.session_id == chat.session_id }
                deleted += 1
                toast = LKToast(text: "Deleted")
            }
            .renamingChats($pendingRename, gateway: { _ in gateway }, profileId: profileId)
            .addingToProjects($addingToProject, gateway: { _ in gateway })
            .sensoryFeedback(.impact(weight: .medium), trigger: deleted)
            .sensoryFeedback(.selection, trigger: sortChoice)
            .lkToast($toast)
            .overlay { if opening { LKBlockingProgress("Opening the chat…") } }
            .onAppear { onScreen = true }
            .onDisappear { onScreen = false }
    }

    // MARK: - The page

    @ViewBuilder
    private var content: some View {
        if loaded {
            VStack(spacing: 0) {
                LKSearchField("Search \(agentName)'s chats", text: $query)
                    .padding(.horizontal, LK.Spacing.lg)
                    .padding(.bottom, LK.Spacing.xs)
                // Matches always come newest first, so there's nothing to choose while searching.
                if searchText.isEmpty { sorts }
                if waiting, !connected || failure?.asked == asked || pager.chats.isEmpty {
                    noList
                } else {
                    // Until Hermes answers, the list from before stays, faded.
                    list
                        .opacity(waiting ? 0.4 : 1)
                        .overlay(alignment: .top) {
                            if waiting {
                                ProgressView().controlSize(.large).padding(.top, 80).accessibilityLabel("Asking Hermes")
                            }
                        }
                        .animation(LK.Motion.respecting(reduceMotion, LK.Motion.snap), value: waiting)
                }
            }
            .animation(LK.Motion.respecting(reduceMotion, LK.Motion.snap), value: searchText.isEmpty)
        } else {
            noList
        }
    }

    /// In the list's place while there's none: not connected, it didn't load, or still asking.
    private var noList: some View {
        LKPage {
            if !connected {
                LKEmpty.notConnected("\(agentName)'s list of chats is", gateway.savedHost?.instanceName)
            } else if let failure, failure.asked == asked {
                LKEmpty.failed("Couldn't Load the Chats", failure.words) {
                    self.failure = nil
                    Task { await load(reset: true) }
                }
            } else {
                LKLoading()
            }
        }
    }

    /// The order, always in sight; goes sideways when the words are big.
    private var sorts: some View {
        ScrollViewReader { scroller in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(ChatSort.allCases) { choice in
                        LKChip(title: choice.title, selected: sort == choice) { sortChoice = choice.rawValue }
                            .accessibilityHint("Sorts the chats")
                            .id(choice)
                    }
                }
                .padding(.horizontal, LK.Spacing.lg)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .onAppear { if sort != .recent { scroller.scrollTo(sort) } }
        }
        .transition(.opacity)
    }

    // A `List` for its swipe actions (owner, 2026-12-23 and 24), dressed as Home's cards.
    private var list: some View {
        // In the words and order it was asked for, also while another one is on its way.
        let shown = shownFor ?? asked
        let cards = pager.chats.map { ChatCard(chat: $0, content: content(for: $0, shown)) }
        // New chats with something written and nothing sent: Hermes doesn't list them yet.
        let drafts = shown.words.isEmpty ? gateway.draftOnlyChats(of: profileId) : []
        return List {
            ForEach(drafts, id: \.self) { key in draftRow(key) }
            if cards.isEmpty, drafts.isEmpty {
                if shown.words.isEmpty {
                    LKEmpty("No Chats Yet", "Your chats with \(agentName) show here, from every app.", symbol: "bubble.left.and.bubble.right")
                        .chatRow()
                } else {
                    LKEmpty("No chats with “\(shown.words)”", "Lekora looks in names and in every message.", symbol: "magnifyingglass")
                        .chatRow()
                }
            }
            if shown.sort == .recent {
                ForEach(LKHomeFeed.sections(cards, date: \.content.date)) { section in
                    LKDayHeader(section.title).chatRow()
                    ForEach(section.items) { card in row(card) }
                }
            } else {
                ForEach(cards) { card in row(card) }
            }
            if loadingMore {
                ProgressView().frame(maxWidth: .infinity).padding(.vertical, LK.Spacing.sm).chatRow()
            } else if moreFailed {
                LKPillButton("Show Older Chats", systemImage: "arrow.clockwise") { Task { await load(reset: false) } }
                    .frame(maxWidth: .infinity)
                    .chatRow()
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 1)
        .contentMargins(.bottom, LK.Spacing.xl, for: .scrollContent)
        .scrollDismissesKeyboard(.immediately)
        .animation(LK.Motion.respecting(reduceMotion, LK.Motion.appear), value: cards.map(\.id))
        .refreshable { await load(reset: true) }
        .id(shown)  // another search or order starts at the top; a refresh or coming back stays put
    }

    private func draftRow(_ key: String) -> some View {
        let agent = AgentKey(instanceId: gateway.savedHost?.instanceId ?? "", profileId: profileId)
        return Button {
            LKKeyboard.dismiss()
            gateway.showChat(key)
            show()
        } label: {
            LKFeedCard(HomeFeed.draftCard(key, of: agent, agentName: agentName, on: gateway), showsAgent: false)
        }
        .buttonStyle(.lkPressable)
        .chatRow()
    }

    /// Cards stay calm: the count only when sorting by messages, the cost only when sorting by cost.
    private func content(for chat: ChatSessionInfo, _ shown: Asked) -> LKFeedCard.Content {
        var chat = chat
        chat.profile_id = chat.profile_id ?? profileId
        var card = HomeFeed.card(chat, agentName: agentName, on: gateway, highlighting: shown.words.isEmpty ? nil : shown.words)
        card.measure = ChatCard.measure(chat, sortedBy: shown.sort)
        return card
    }

    /// A card, with Delete on a swipe left and Rename on a swipe right, that loads the next page when the last one shows.
    private func row(_ card: ChatCard) -> some View {
        let chat = card.chat
        return Button { open(chat) } label: {
            LKFeedCard(card.content, showsAgent: false)
        }
        .buttonStyle(.lkPressable)
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous))
        .contextMenu {
            if gateway.hasMultipleChats ? gateway.opensAtOnce(owned(chat)) : chat.current && openCurrent != nil {
                Button("Continue", systemImage: "arrow.right.circle") { open(chat) }
            } else {
                Button("Read", systemImage: "text.bubble") { open(chat) }
            }
            Button("Rename", systemImage: "pencil") { pendingRename = chat }
            if gateway.projects != nil, let target = ProjectChatTarget(chat, profileId: profileId) {
                Button("Add to Project", systemImage: "folder.badge.plus") { addingToProject = target }
            }
            Button("Delete…", systemImage: "trash", role: .destructive) { pendingDelete = chat }
        }
        .chatRow()
        .onAppear {
            if chat.id == pager.chats.last?.id { Task { await load(reset: false) } }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            // Not `.destructive`: that takes the card away before the question is answered.
            Button("Delete…", systemImage: "trash") { pendingDelete = chat }
                .tint(LK.Palette.danger)
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button("Rename", systemImage: "pencil") { pendingRename = chat }
                .tint(LK.Palette.accent)
        }
    }

    private func open(_ chat: ChatSessionInfo) {
        LKKeyboard.dismiss()
        guard gateway.hasMultipleChats else {
            if chat.current, let openCurrent { openCurrent() } else { opened = chat }
            return
        }
        let listed = owned(chat)
        if let live = gateway.liveKey(for: listed) {
            gateway.openAgent(live)
            show()
        } else if gateway.opensAtOnce(listed), !opening {
            opening = true
            Task {
                defer { opening = false }
                do {
                    let opened = try await gateway.openChat(chat.session_id, in: profileId)
                    guard onScreen else { return }
                    gateway.showChat(opened)
                    show()
                } catch {
                    if onScreen { opened = chat }  // e.g. it's replying elsewhere: read it
                }
            }
        } else {
            opened = chat
        }
    }

    /// The chat with its agent said (older plugins leave it out).
    private func owned(_ chat: ChatSessionInfo) -> ChatSessionInfo {
        var chat = chat
        chat.profile_id = chat.profile_id ?? profileId
        return chat
    }

    private func show() {
        if let showLive { showLive() } else { dismiss() }
    }

    /// Closes this list from the chat open over it. Pushed, it can't go while covered: the chat goes first.
    private func close() {
        if !standalone {
            closing = true
            opened = nil
        }
        dismiss()
    }

    /// The first page (`reset`), or the next one while there are more.
    private func load(reset: Bool) async {
        let wanted = asked
        guard let ask = reset ? ChatPager.first : pager.next(wanted.sort, searching: !wanted.words.isEmpty),
              reset || (!loadingMore && shownFor == wanted) else { return }
        if reset {
            round += 1
            failure = nil
        }
        let mine = round
        loadingMore = !reset
        moreFailed = false
        defer { if mine == round { loadingMore = false } }
        do {
            let page = try await gateway.listChats(in: profileId, query: wanted.words.isEmpty ? nil : wanted.words,
                                                   before: ask.before, limit: ask.limit, sort: wanted.sort, offset: ask.offset)
            // Another search or order was asked for meanwhile: this answer isn't for it.
            guard !Task.isCancelled, wanted == asked, mine == round else { return }
            pager.take(page, for: ask)
            shownFor = wanted
            failure = nil
            loaded = true
        } catch {
            guard !Task.isCancelled, !(error is CancellationError), wanted == asked, mine == round else { return }
            if waiting {
                failure = (wanted, error.localizedDescription)
            } else {
                if !reset { moreFailed = true }
                toast = LKToast(text: "Couldn't load the chats: \(error.localizedDescription)")
            }
        }
    }
}

/// A chat in All Chats and what its card shows.
struct ChatCard: Identifiable {
    let chat: ChatSessionInfo
    let content: LKFeedCard.Content
    var id: String { chat.id }

    /// What the list is sorted by, for the card: nothing for Newest, or when Hermes has no figure.
    static func measure(_ chat: ChatSessionInfo, sortedBy sort: ChatSort) -> LKFeedCard.Content.Measure? {
        switch sort {
        case .recent:
            return nil
        case .messages:
            guard chat.messages > 0 else { return nil }
            return .init(symbol: "bubble.left", text: "\(chat.messages)", spoken: "\(chat.messages) message\(chat.messages == 1 ? "" : "s")")
        case .cost:
            return chat.costLabel.map { .init(text: $0, spoken: "Cost \($0)") }
        }
    }
}

private extension View {
    /// A row of the `List` that looks like the other pages: the card alone on the canvas.
    func chatRow() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, LK.Spacing.lg)
            .padding(.vertical, LK.Spacing.md / 2)
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }
}

/// All Chats' pages: the first, then the next ones added as you scroll (each chat once).
struct ChatPager: Equatable {
    var chats: [ChatSessionInfo] = []
    var more = false
    var current: String?
    /// How many the host has sent (the next `offset`, when sorting by messages or cost).
    var consumed = 0
    /// The newest chats were asked for again in one go (see `next`).
    var afresh = false

    /// One page to ask for. `afresh`: it takes the place of what's here.
    struct Ask: Equatable {
        var before: Double?
        var offset: Int?
        var limit = 50
        var afresh = false
    }
    static let first = Ask(offset: 0, afresh: true)

    /// The next page, while there is one. Plugins from before 2026-12-24 could leave out a chat where one
    /// page of Newest ended and the next began, so the second page asks for the newest 200 in one go.
    func next(_ sort: ChatSort, searching: Bool) -> Ask? {
        guard more else { return nil }
        guard sort == .recent else { return nextOffset.map { Ask(offset: $0) } }
        guard let before = nextBefore else { return nil }
        if searching { return Ask(before: before) }
        return afresh ? Ask(before: before, limit: 200) : Ask(limit: 200, afresh: true)
    }

    mutating func take(_ page: ChatSessionsData, for ask: Ask) {
        if ask.afresh { reset(with: page) } else { append(page) }
        afresh = ask.limit > Self.first.limit
    }

    mutating func reset(with page: ChatSessionsData) {
        chats = []
        consumed = 0
        current = page.current
        append(page)
    }

    mutating func append(_ page: ChatSessionsData) {
        let known = Set(chats.map(\.session_id))
        chats += page.chats.filter { !known.contains($0.session_id) }
        consumed += page.chats.count
        more = (page.more ?? false) && !page.chats.isEmpty
        if let current = page.current { self.current = current }
    }

    /// Chats deleted (here or on another phone): out of the list, and the host's list is one shorter too.
    mutating func remove(where gone: (ChatSessionInfo) -> Bool) {
        let before = chats.count
        chats.removeAll(where: gone)
        consumed = max(0, consumed - (before - chats.count))
    }

    /// Where the next page starts when sorting by messages or cost.
    var nextOffset: Int? { more ? consumed : nil }

    /// Where the next page starts: just before the oldest chat here.
    var nextBefore: Double? {
        guard more, let oldest = chats.last else { return nil }
        return oldest.last_at ?? oldest.started_at
    }
}

/// One chat to read: from Lekora or another app (Desktop, Terminal, …), read-only, kept up to
/// date while open. Continue Here makes it this agent's Lekora chat (Hermes' own /resume); a chat
/// from another app needs Lekora on Hermes' admin list, added the first time (docs/continuity.md).
struct ChatReaderView: View {
    @ObservedObject var gateway: GatewayClient
    let profileId: String
    let agentName: String
    let chat: ChatSessionInfo
    let continued: () -> Void
    @State private var messages: [ChatMessageData]?
    /// Why the words aren't here (it keeps trying).
    @State private var failure: String?
    /// Refreshing stopped working, and it's been said.
    @State private var behind = false
    @State private var resuming = false
    /// Over the button: why it couldn't be continued, or what Lekora changed in Hermes' settings.
    @State private var notice: (kind: LKNotice.Kind, words: String)?
    @State private var toast: LKToast?
    @State private var pendingDelete: ChatSessionInfo?
    @State private var pendingRename: ChatSessionInfo?
    @State private var presence = Presence()
    @State private var openedArtifact: ArtifactCard?
    /// The files the viewer shows, and the one being fetched to show (`FileToView.id`).
    @State private var openedFiles: FilesToView?
    @State private var openingFile: String?
    /// The voice note or audio file on its way to the phone.
    @State private var fetching: String?
    @StateObject private var player = VoicePlayer()
    @Environment(\.dismiss) private var dismissReader
    /// With several chats per agent: the first message, typed here.
    @State private var draft = ""
    @FocusState private var typing: Bool

    /// Whether this page is still open, for work that ends after it's gone.
    private final class Presence { var open = true }

    /// How often an open chat looks for new messages from the other app.
    static let refreshInterval: UInt64 = 4_000_000_000

    private var title: String { LKChatText.preview(gateway.displayTitle(for: chat)) }
    private var connected: Bool {
        if case .connected = gateway.state { return true }
        return false
    }

    var body: some View {
        LKPage(spacing: LK.Spacing.sm) {
            header
            if let messages {
                if messages.isEmpty {
                    LKEmpty("Nothing to Read", "This chat has no messages to show.", symbol: "bubble.left")
                }
                ForEach(Array(messages.enumerated()), id: \.offset) { _, message in
                    row(message)
                }
            } else if !connected {
                LKEmpty.notConnected("This chat is", gateway.savedHost?.instanceName)
            } else if let failure {
                LKEmpty.failed("Couldn't Load This Chat", failure) {
                    self.failure = nil
                    Task { await load() }
                }
            } else {
                LKLoading()
            }
        }
        .defaultScrollAnchor(messages?.isEmpty == false ? .bottom : .top)
        .lkToast($toast)
        .lkBottomBar { bar }
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: LK.Spacing.sm) {
                    LKAgentAvatar(id: profileId, palette: gateway.avatarPalettes[profileId], size: 28)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(title)
                            .font(LK.Typography.headline)
                            .lineLimit(1)
                        Text([agentName, chat.sourceTag].compactMap { $0 }.joined(separator: " · "))
                            .font(LK.Typography.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("Rename", systemImage: "pencil") { pendingRename = chat }
                    Button("Delete…", systemImage: "trash", role: .destructive) { pendingDelete = chat }
                } label: {
                    Label("More", systemImage: "ellipsis")
                }
            }
        }
        .deletingChats($pendingDelete, gateway: { _ in gateway }, profileId: profileId) { _ in dismissReader() }
        .renamingChats($pendingRename, gateway: { _ in gateway }, profileId: profileId)
        .onAppear { presence.open = true }
        .onDisappear {
            presence.open = false
            player.stop()
        }
        .fileViewer($openedFiles)
        .letsGo(of: $openingFile, elsewhere: [openedArtifact != nil, pendingDelete != nil, pendingRename != nil])
        #if os(iOS)
        .fullScreenCover(item: $openedArtifact) { artifact in
            ArtifactViewer(gateway: gateway, profileId: profileId, artifactId: artifact.artifact_id, agentName: agentName,
                           title: artifact.title,
                           sent: {
                               let answersIn = gateway.hasMultipleChats ? "this chat" : "its Lekora chat"
                               toast = LKToast(text: "\(agentName) answers in \(answersIn)")
                           },
                           chatForRequests: {
                               // The document's own chat: the live one on this conversation, or it's opened as one.
                               guard gateway.hasMultipleChats else { return profileId }
                               var listed = chat
                               listed.profile_id = listed.profile_id ?? profileId
                               if let live = gateway.liveKey(for: listed) { return live }
                               return try await gateway.openChat(chat.session_id, in: profileId)
                           })
        }
        #endif
        .task {
            await load()
            // New messages from the other app show up while it's open.
            while (try? await Task.sleep(nanoseconds: Self.refreshInterval)) != nil, !Task.isCancelled {
                await load()
            }
        }
    }

    // MARK: - The page

    private var header: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            Text(title)
                .font(LK.Typography.title)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            LKFlow(spacing: 8, lineSpacing: 6) {
                if let app = chat.sourceTag {
                    LKTag(app, symbol: LKAppGlyph.symbol(for: chat.source), tint: KanbanBoard.ocean)
                }
                if let date = chat.lastDate {
                    Text(LKTime.separatorLabel(date)).font(LK.Typography.subheadline).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, LK.Spacing.sm)
        .padding(.bottom, LK.Spacing.md)
    }

    @ViewBuilder
    private var bar: some View {
        if let notice { LKNotice(notice.kind, notice.words) }
        if gateway.hasMultipleChats {
            composer
        } else {
            readOnlyBar
        }
    }

    @ViewBuilder
    private var composer: some View {
        Text(resuming ? "Continuing…" : "Your reply continues this chat on your phone.")
            .font(LK.Typography.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        LKComposer("Message \(agentName)", text: $draft,
                   canSend: connected && !resuming && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   focus: $typing, onSend: sendFirst)
            .padding(.horizontal, -LK.Spacing.lg)  // the bar and the composer each have their own margin
    }

    /// Continue Here, then the message into it (docs/multiple-chats.md). Sending is the go-ahead, as the
    /// Continue Here tap is.
    private func sendFirst() {
        let text = draft
        guard connected, !resuming, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        resuming = true
        notice = nil
        let allowed = gateway.continuityAllowed
        Task {
            defer { resuming = false }
            do {
                let opened = try await gateway.openChat(chat.session_id, in: profileId)
                if !allowed, gateway.continuityAllowed {
                    // Only the first time on an instance: what changed, in plain words.
                    gateway.news = "Your phone can now continue chats from your other apps. Hermes' settings were backed up first."
                }
                draft = ""
                if presence.open { gateway.showChat(opened) }
                await gateway.sendMessage(text, to: opened)
                if presence.open { continued() }
            } catch let error as HostError {
                notice = (.warning, error.reason)  // Hermes' own words
            } catch {
                notice = (.warning, "Couldn't continue it: \(error.localizedDescription)")
            }
        }
    }

    @ViewBuilder
    private var readOnlyBar: some View {
        if !chat.current {
            LKPrimaryButton(resuming ? "Continuing…" : "Continue Here", systemImage: "arrow.uturn.forward") {
                continueHere()
            }
            .disabled(resuming || !connected)
        }
        Label(chat.current ? "Read only. This is the chat you're in now." : "Read only. Continue Here to reply from your phone.",
              systemImage: "lock.fill")
            .font(LK.Typography.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
    }

    private func load() async {
        do {
            let fresh = try await gateway.chatHistory(chat.session_id, in: profileId)
            guard !Task.isCancelled else { return }
            if fresh != messages { messages = fresh }
            failure = nil
            behind = false
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            if messages == nil {
                failure = error.localizedDescription
            } else if !behind {
                behind = true  // said once, not every few seconds
                toast = LKToast(text: "Couldn't refresh: \(error.localizedDescription)")
            }
        }
    }

    @ViewBuilder
    private func row(_ message: ChatMessageData) -> some View {
        let fromUser = message.role == "user"
        if message.role == "system" {
            LKSystemNotice(message.text)
        } else if let tree = message.delegation {
            LKDelegationCard(tree, agentName: agentName, nameFor: gateway.agentName, stop: nil)
        } else if let artifact = message.artifact {
            LKArtifactCard(artifact: artifact, fromUser: fromUser) { openedArtifact = artifact }
            words(message)
        } else if let review = message.review, !review.isEmpty {
            LKReviewCard(artifact: message.about, comments: review) { openedArtifact = message.about }
            words(message)
        } else {
            if let about = message.about {
                LKArtifactChip(artifact: about) { openedArtifact = about }
            }
            if let voice = message.voice {
                voiceNote(voice, in: message)
            } else {
                if let files = message.files, !files.isEmpty { attached(files, to: message) }
                words(message)
            }
        }
    }

    @ViewBuilder
    private func words(_ message: ChatMessageData) -> some View {
        if !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            LKMessageBubble(message.text, from: message.role == "user" ? .user : .agent)
        }
    }

    @ViewBuilder
    private func voiceNote(_ voice: VoiceDetails, in message: ChatMessageData) -> some View {
        let fromUser = message.role == "user"
        if let file = message.files?.first {
            let id = "\(message.seq)"
            LKVoiceFollowing(player.currentId == id ? player.position : nil) { progress in
                LKVoiceBubble(voice, fromUser: fromUser, transcript: message.transcript ?? message.text,
                              isPlaying: player.currentId == id && player.isPlaying,
                              progress: progress,
                              loading: fetching == id,
                              note: player.failedId == id ? "This iPhone can't play it" : nil,
                              onToggle: { play(file, as: id) },
                              onSeek: { seek(file, as: id, to: $0) })
            }
        } else {
            let heard = message.transcript ?? message.text
            LKMessageBubble(heard.isEmpty ? "Voice note" : "Voice note: \(heard)", from: fromUser ? .user : .agent)
        }
    }

    /// Audio plays right here; photos and other files open in the file viewer (as in the chat).
    @ViewBuilder
    private func attached(_ files: [ChatFile], to message: ChatMessageData) -> some View {
        let fromUser = message.role == "user"
        ForEach(files.filter { $0.kind == "audio" }) { file in
            let id = "\(message.seq)-\(file.id)"
            LKVoiceFollowing(player.currentId == id ? player.position : nil) { progress in
                LKAudioFileBubble(file, fromUser: fromUser,
                                  isPlaying: player.currentId == id && player.isPlaying,
                                  progress: progress,
                                  loading: fetching == id,
                                  onToggle: { play(file, as: id) },
                                  onSeek: { seek(file, as: id, to: $0) })
            }
        }
        let others = files.filter { $0.kind != "audio" }
        if !others.isEmpty {
            LKMessageFiles(others, fromUser: fromUser, opening: openingFile,
                           instance: gateway.savedHost?.instanceId, ready: connected,
                           load: { file in try? await gateway.fileURL(for: file) },
                           picture: { file in await gateway.pictureFile(file) },
                           open: { file in open(file, among: others) })
        }
    }

    private func open(_ file: ChatFile, among files: [ChatFile]) {
        fetching = nil  // audio still on its way doesn't start behind it
        FilesToView(files, first: file, from: gateway)
            .open(in: $openedFiles, waiting: $openingFile, here: gateway.cachedFileURL(file) != nil) { error in
                toast = LKToast(text: "Couldn't open \(file.name): \(error.localizedDescription)")
            }
    }

    private func play(_ file: ChatFile, as id: String) {
        fetch(file, as: id) { player.toggle(id: id, url: $0) }
    }

    private func seek(_ file: ChatFile, as id: String, to fraction: Double) {
        fetch(file, as: id) { player.seek(id: id, url: $0, to: fraction) }
    }

    /// The sound on the phone, fetched first if it isn't here yet; says so if it can't be.
    private func fetch(_ file: ChatFile, as id: String, then use: @escaping (URL) -> Void) {
        openingFile = nil
        if let here = gateway.cachedFileURL(file) { return use(here) }
        fetching = id
        Task {
            defer { if fetching == id { fetching = nil } }
            do {
                let url = try await gateway.fileURL(for: file)
                // Gone back, or something else tapped meanwhile: it doesn't open by itself.
                if presence.open, fetching == id { use(url) }
            } catch {
                toast = LKToast(text: "Couldn't open \(file.name): \(error.localizedDescription)")
            }
        }
    }

    private func continueHere() {
        resuming = true
        notice = nil
        Task {
            defer { resuming = false }
            do {
                if let note = try await gateway.continueChat(chat.session_id, in: profileId), !note.isEmpty {
                    // Only the first time on an instance. The plugin's note names settings and paths (kept in
                    // Hermes' log); the owner gets plain words, plus the one thing they may need to do.
                    notice = (.info, "Done: your phone can now continue chats from your other apps. Hermes' settings were backed up first."
                        + (note.localizedCaseInsensitiveContains("restart") ? " Restart Hermes for it to take effect." : ""))
                    try? await Task.sleep(nanoseconds: 3_000_000_000)  // long enough to read
                }
                // Gone back meanwhile: the chat is continued, but nobody is pulled into it.
                if presence.open { continued() }
            } catch let error as HostError where error.code == "RESUME_REFUSED" {
                notice = (.warning, error.reason)  // Hermes' own words
            } catch {
                notice = (.warning, "Couldn't continue it: \(error.localizedDescription)")
            }
        }
    }
}

/// Deleting a chat (owner, 2026-12-23; docs/continuity.md): always asks first, then removes it from
/// Hermes everywhere (the instance keeps a copy). Lists drop it as soon as it's gone.
struct ChatDeleting: ViewModifier {
    @Binding var pending: ChatSessionInfo?
    /// The instance the chat lives on.
    let gateway: (ChatSessionInfo) -> GatewayClient?
    /// For chats without one (older plugins): the agent it belongs to.
    var profileId: String?
    var deleted: (ChatSessionInfo) -> Void = { _ in }
    @State private var failure: String?

    static let title = "Delete this chat?"
    static let message = "It's removed from Hermes everywhere, including the desktop app. A copy is kept on your Hermes instance."

    func body(content: Content) -> some View {
        content
            .alert(Self.title, isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                   presenting: pending) { chat in
                Button("Delete", role: .destructive) { delete(chat) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text(Self.message)
            }
            .alert("Couldn't delete the chat", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(failure ?? "")
            }
    }

    private func delete(_ chat: ChatSessionInfo) {
        guard let client = gateway(chat), let agent = chat.profile_id ?? profileId else { return }
        Task {
            do {
                try await client.deleteChat(chat.session_id, in: agent)
                deleted(chat)
            } catch let error as HostError {
                failure = error.reason  // e.g. "Ted is still replying in this chat. Try again when it's done."
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

extension View {
    /// Asks "Delete this chat?" for `pending`, then deletes it.
    func deletingChats(_ pending: Binding<ChatSessionInfo?>, gateway: @escaping (ChatSessionInfo) -> GatewayClient?,
                       profileId: String? = nil, deleted: @escaping (ChatSessionInfo) -> Void = { _ in }) -> some View {
        modifier(ChatDeleting(pending: pending, gateway: gateway, profileId: profileId, deleted: deleted))
    }
}

/// Renaming a chat (owner, 2026-12-24; docs/continuity.md): asks for the new name, filled in with the
/// current one, then renames it in Hermes everywhere (the desktop app shows it too). Lists show the
/// new name as soon as it's saved, on every phone. Hermes' refusals are shown in plain words.
struct ChatRenaming: ViewModifier {
    @Binding var pending: ChatSessionInfo?
    /// The instance the chat lives on.
    let gateway: (ChatSessionInfo) -> GatewayClient?
    /// For chats without one (older plugins): the agent it belongs to.
    var profileId: String?
    var renamed: (ChatSessionInfo, String) -> Void = { _, _ in }
    /// How to rename it, when not by its id alone (Chat Settings: a new chat may not be saved yet).
    var rename: ((ChatSessionInfo, String) async throws -> Void)?
    @State private var name = ""
    @State private var failure: String?

    static let title = "Rename Chat"
    static let message = "The new name shows everywhere, including the desktop app."

    /// What the name field starts with: the chat's own name (a chat without one starts empty, since
    /// what's shown for it is its last words).
    static func startingName(_ chat: ChatSessionInfo, in client: GatewayClient?) -> String {
        if let agent = chat.profile_id, let renamed = client?.renamedTitle(profileId: agent, sessionId: chat.session_id) {
            return renamed
        }
        return chat.title ?? ""
    }

    func body(content: Content) -> some View {
        content
            .alert(Self.title, isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                   presenting: pending) { chat in
                TextField("Name", text: $name)
                Button("Cancel", role: .cancel) {}
                Button("Save") { save(chat) }  // never disabled: an alert's button doesn't look it, so an empty name says why
            } message: { _ in
                Text(Self.message)
            }
            .onChange(of: pending) { _, chat in
                if let chat { name = Self.startingName(chat, in: gateway(chat)) }
            }
            .alert("Couldn't rename the chat", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(failure ?? "")
            }
    }

    private func save(_ chat: ChatSessionInfo) {
        let wanted = name
        guard let client = gateway(chat), let agent = chat.profile_id ?? profileId else { return }
        guard !wanted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            Task {
                try? await Task.sleep(for: .milliseconds(400))  // once the name box has closed
                failure = "Give the chat a name."
            }
            return
        }
        Task {
            do {
                if let rename { return try await rename(chat, wanted) }
                let stored = try await client.renameChat(chat.session_id, to: wanted, in: agent)
                renamed(chat, stored)
            } catch let error as HostError {
                failure = error.reason  // e.g. "Another chat is already called “Golf trip”. Pick a different name."
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

extension View {
    /// Asks for a new name for `pending` (filled in with its current one), then renames it everywhere.
    func renamingChats(_ pending: Binding<ChatSessionInfo?>, gateway: @escaping (ChatSessionInfo) -> GatewayClient?,
                       profileId: String? = nil,
                       renamed: @escaping (ChatSessionInfo, String) -> Void = { _, _ in },
                       rename: ((ChatSessionInfo, String) async throws -> Void)? = nil) -> some View {
        modifier(ChatRenaming(pending: pending, gateway: gateway, profileId: profileId, renamed: renamed, rename: rename))
    }
}
