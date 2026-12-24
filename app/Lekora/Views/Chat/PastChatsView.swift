import SwiftUI

/// All Chats (docs/chats.md, docs/continuity.md): an agent's conversations from every app
/// (Lekora, Desktop, Terminal, …) as Hermes keeps them, grouped Today / Yesterday / This Week /
/// Earlier, with its own search. Automated runs stay hidden. Sort: Newest (grouped by day), Most
/// Messages or Highest Cost (one list, with the count or the cost on each row). One can be read
/// here, continued (Hermes' own /resume), which makes it the Lekora chat, deleted (swipe left) or
/// renamed (swipe right).
struct PastChatsView: View {
    @ObservedObject var gateway: GatewayClient
    let profileId: String
    let agentName: String
    /// Opened on its own (the chat's "Earlier chats"), not pushed from Chat Settings.
    var standalone = false
    /// From Home: the current chat opens the agent's Lekora chat instead of being read here.
    var openCurrent: (() -> Void)? = nil
    /// After Continue Here (default: close this list).
    var continued: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var pager = ChatPager()
    @State private var loaded = false
    @State private var loadingMore = false
    @State private var failure: String?
    @State private var query = ""
    @State private var pendingDelete: ChatSessionInfo?
    @State private var pendingRename: ChatSessionInfo?
    @AppStorage("chatSort") private var sortChoice = ChatSort.recent.rawValue

    private var searchText: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var sort: ChatSort { ChatSort(rawValue: sortChoice) ?? .recent }
    /// Searching is always newest first (the host orders matches by time).
    private var shownSort: ChatSort { searchText.isEmpty ? sort : .recent }

    var body: some View {
        List {
            if pager.chats.isEmpty {
                if let failure {
                    LKNotice(.warning, failure)
                } else if !loaded {
                    HStack { Spacer(); ProgressView(); Spacer() }
                } else if !searchText.isEmpty {
                    note("No chats with “\(searchText)”.")
                } else {
                    note("No chats with \(agentName) yet.")
                }
            }
            if shownSort == .recent {
                ForEach(LKChatSections.group(pager.chats)) { section in
                    Section(section.title) {
                        ForEach(section.chats) { chat in listed(chat) }
                    }
                }
            } else {
                ForEach(pager.chats) { chat in listed(chat) }
            }
            if loadingMore {
                HStack { Spacer(); ProgressView(); Spacer() }
            }
        }
        .searchable(text: $query, prompt: "Search \(agentName)'s chats")
        .task(id: "\(searchText)|\(sortChoice)") {
            // A moment after typing stops (straight away the first time).
            if loaded { try? await Task.sleep(nanoseconds: 300_000_000) }
            guard !Task.isCancelled else { return }
            await load(reset: true)
        }
        .refreshable { await load(reset: true) }
        .navigationTitle("All Chats")
        .navigationSubtitle(agentName)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if standalone {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Picker("Sort", selection: $sortChoice) {
                        ForEach(ChatSort.allCases) { choice in
                            Label(choice.title, systemImage: choice.systemImage).tag(choice.rawValue)
                        }
                    }
                } label: {
                    Label("Sort", systemImage: "arrow.up.arrow.down.circle")
                }
                .accessibilityLabel("Sort chats")
                .accessibilityValue(sort.title)
            }
        }
        .onChange(of: gateway.deletedChats) { _, _ in
            pager.remove { gateway.isDeleted($0) }
        }
        .deletingChats($pendingDelete, gateway: { _ in gateway }, profileId: profileId)
        .renamingChats($pendingRename, gateway: { _ in gateway }, profileId: profileId)
    }

    /// A row, with Delete on a swipe left and Rename on a swipe right, that loads the next page when the last one shows.
    private func listed(_ chat: ChatSessionInfo) -> some View {
        row(chat)
            .onAppear {
                if chat.id == pager.chats.last?.id { Task { await load(reset: false) } }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button("Delete", systemImage: "trash", role: .destructive) { pendingDelete = chat }
                    .tint(.red)
            }
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                Button("Rename", systemImage: "pencil") { pendingRename = chat }
                    .tint(LK.Palette.accent)
            }
    }

    @ViewBuilder
    private func row(_ chat: ChatSessionInfo) -> some View {
        // Rows stay calm: the count only when sorting by messages, the cost only when sorting by cost.
        let line = LKChatLine(LKChatLine.Content(gateway.retitled(chat), withPreview: true, highlighting: searchText),
                              showsCount: shownSort == .messages, showsCost: shownSort == .cost)
        if chat.current, let openCurrent {
            Button(action: openCurrent) { line }
                .buttonStyle(.plain)
        } else {
            NavigationLink {
                ChatReaderView(gateway: gateway, profileId: profileId, agentName: agentName, chat: chat) {
                    if let continued { continued() } else { dismiss() }
                }
            } label: {
                line
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(LK.Typography.callout)
            .foregroundStyle(.secondary)
    }

    /// The first page (`reset`), or the next one while there are more.
    private func load(reset: Bool) async {
        let order = shownSort
        let before = reset ? nil : pager.nextBefore
        let offset = reset ? 0 : pager.nextOffset
        let hasNext = order == .recent ? before != nil : offset != nil
        guard reset || (hasNext && !loadingMore) else { return }
        if !reset { loadingMore = true }
        defer { loadingMore = false }
        do {
            let page = try await gateway.listChats(in: profileId, query: searchText.isEmpty ? nil : searchText,
                                                   before: order == .recent ? before : nil, sort: order,
                                                   offset: order == .recent ? nil : offset)
            if reset { pager.reset(with: page) } else { pager.append(page) }
            failure = nil
        } catch is CancellationError {
            return
        } catch {
            if reset, pager.chats.isEmpty { failure = "Couldn't load the chats: \(error.localizedDescription)" }
        }
        loaded = true
    }
}

/// All Chats' pages: the first, then the next ones added as you scroll (each chat once).
struct ChatPager: Equatable {
    var chats: [ChatSessionInfo] = []
    var more = false
    var current: String?
    /// How many the host has sent (the next `offset`, when sorting by messages or cost).
    var consumed = 0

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
/// from another app needs Lekora on Hermes' admin list first, asked once (docs/continuity.md).
struct ChatReaderView: View {
    @ObservedObject var gateway: GatewayClient
    let profileId: String
    let agentName: String
    let chat: ChatSessionInfo
    let continued: () -> Void
    @State private var messages: [ChatMessageData]?
    @State private var failure: String?
    @State private var resuming = false
    @State private var askingPermission = false
    @State private var pendingDelete: ChatSessionInfo?
    @State private var pendingRename: ChatSessionInfo?
    @Environment(\.dismiss) private var dismissReader
    /// What Lekora changed in Hermes' settings, shown for a moment.
    @State private var changed: String?

    /// How often an open chat looks for new messages from the other app.
    static let refreshInterval: UInt64 = 4_000_000_000

    private var whereFrom: String {
        chat.isFromOtherApp ? "From \(chat.sourceTag ?? "another app")" : "Lekora chat"
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: LK.Spacing.sm) {
                Text(gateway.displayTitle(for: chat))
                    .font(LK.Typography.headline)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, LK.Spacing.xs)
                if let messages {
                    if messages.isEmpty {
                        Text("No messages to show in this chat.")
                            .font(LK.Typography.callout)
                            .foregroundStyle(.secondary)
                            .padding()
                    }
                    ForEach(Array(messages.enumerated()), id: \.offset) { _, message in
                        row(message)
                    }
                } else if failure == nil {
                    ProgressView().padding()
                }
                if let failure {
                    LKNotice(.warning, failure)
                }
                if let changed {
                    LKNotice(.info, changed)
                }
            }
            .padding(.horizontal, LK.Spacing.lg)
            .padding(.vertical, LK.Spacing.md)
        }
        .defaultScrollAnchor(.bottom)
        .lkScreenBackground()
        .navigationTitle(gateway.displayTitle(for: chat))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: LK.Spacing.sm) {
                    LKAgentAvatar(id: profileId, palette: gateway.avatarPalettes[profileId], size: 26)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(agentName)
                            .font(LK.Typography.headline)
                            .lineLimit(1)
                        Text(whereFrom)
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
                    Button("Delete", systemImage: "trash", role: .destructive) { pendingDelete = chat }
                } label: {
                    Label("More", systemImage: "ellipsis.circle")
                }
            }
        }
        .deletingChats($pendingDelete, gateway: { _ in gateway }, profileId: profileId) { _ in dismissReader() }
        .renamingChats($pendingRename, gateway: { _ in gateway }, profileId: profileId)
        .safeAreaInset(edge: .bottom) {
            if !chat.current {
                VStack(spacing: LK.Spacing.xs) {
                    LKPrimaryButton(resuming ? "Continuing…" : "Continue Here", systemImage: "arrow.uturn.forward") {
                        continueHere()
                    }
                    .disabled(resuming)
                    Text("Read only. Continue Here to reply from your phone.")
                        .font(LK.Typography.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, LK.Spacing.lg)
                .padding(.vertical, LK.Spacing.sm)
                .background(.bar)
            }
        }
        .alert("Continue chats from your other apps?", isPresented: $askingPermission) {
            Button("Allow") { continueHere(allowing: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your phone can pick up chats you started on the desktop or in the terminal. Lekora changes one Hermes setting to allow it, and backs it up first.")
        }
        .task {
            await load()
            // New messages from the other app show up while it's open.
            while (try? await Task.sleep(nanoseconds: Self.refreshInterval)) != nil, !Task.isCancelled {
                await load()
            }
        }
    }

    private func load() async {
        do {
            let fresh = try await gateway.chatHistory(chat.session_id, in: profileId)
            if fresh != messages { messages = fresh }
            if failure?.hasPrefix("Couldn't load") == true { failure = nil }
        } catch is CancellationError {
        } catch {
            if messages == nil { failure = "Couldn't load it: \(error.localizedDescription)" }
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
            LKArtifactCard(artifact: artifact, fromUser: fromUser) {}
        } else if let review = message.review, !review.isEmpty {
            LKReviewCard(artifact: message.about, comments: review) {}
        } else {
            let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let shown = !text.isEmpty ? message.text
                : message.voice != nil ? "🎤 Voice note" + (message.transcript.map { ": \($0)" } ?? "")
                : (message.files?.isEmpty == false ? "📎 " + (message.files ?? []).map(\.name).joined(separator: ", ") : "")
            if !shown.isEmpty {
                LKMessageBubble(shown, from: fromUser ? .user : .agent)
            }
        }
    }

    private func continueHere(allowing: Bool = false) {
        resuming = true
        failure = nil
        Task {
            defer { resuming = false }
            do {
                switch try await gateway.continueChat(chat.session_id, in: profileId, allow: allowing) {
                case .needsPermission:
                    askingPermission = true
                case .continued(let note):
                    if let note, !note.isEmpty {
                        // The plugin's note names settings and paths (kept in Hermes' log); the owner
                        // gets plain words, plus the one thing they may need to do.
                        changed = "Done: your phone can now continue chats from your other apps. Hermes' settings were backed up first."
                            + (note.localizedCaseInsensitiveContains("restart") ? " Restart Hermes for it to take effect." : "")
                        try? await Task.sleep(nanoseconds: 3_000_000_000)  // long enough to read
                    }
                    continued()
                }
            } catch let error as HostError where error.code == "RESUME_REFUSED" {
                failure = error.reason  // Hermes' own words
            } catch {
                failure = "Couldn't continue it: \(error.localizedDescription)"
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
                       renamed: @escaping (ChatSessionInfo, String) -> Void = { _, _ in }) -> some View {
        modifier(ChatRenaming(pending: pending, gateway: gateway, profileId: profileId, renamed: renamed))
    }
}
