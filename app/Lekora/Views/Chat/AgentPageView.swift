import SwiftUI

/// An agent's page (docs/home-feed.md), opened from its circle on Home: its bot big, its name and
/// model; Continue (its current Lekora chat, as tapping the agent used to) and New Chat; its own
/// search; its chats from every app grouped by day as cards (the one Continue opens marked
/// "Current"); All Chats for the older ones. A soft wash of its colour at the top.
struct AgentPageView: View {
    @ObservedObject var gateway: GatewayClient
    let key: AgentKey
    let profile: ProfileData
    /// With several instances: which one it's on.
    let instanceName: String?
    let zoom: Namespace.ID
    /// Its newest chat.
    let continueChat: () -> Void
    /// One of its live chats, by key.
    let showChat: (String) -> Void
    let newChat: () -> Void
    /// A chat from another app (or an earlier Lekora one) to read; the card it zooms out of.
    let read: (ChatSessionInfo, String) -> Void
    let openAll: () -> Void

    @State private var query = ""
    @State private var chats: [ChatSessionInfo]?
    @State private var more = false
    @State private var failure: String?
    @State private var pendingDelete: ChatSessionInfo?
    @State private var pendingRename: ChatSessionInfo?
    @State private var addingToProject: ProjectChatTarget?
    @State private var continues = 0
    @State private var deleted = 0
    @State private var titleShown = false
    /// A chat that takes a moment to open doesn't push itself once this page is left.
    @State private var onScreen = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var profileId: String { profile.profile_id }
    private var isConnected: Bool {
        if case .connected = gateway.state { return true }
        return false
    }
    private var look: LKAgentLook { LKAgentLook(id: profileId, palette: gateway.avatarPalettes[profileId]) }
    private var searchText: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// "GPT-5.5 · Default instance": what's known of its model, and where it is.
    private var subtitle: String {
        var parts: [String] = []
        if let model = gateway.chatSettings[profileId]?.model?.model, !model.isEmpty {
            parts.append(Self.modelName(model))
        }
        if let instanceName { parts.append(instanceName) }
        return parts.joined(separator: " · ")
    }

    /// "openai/gpt-5.5" -> "gpt-5.5": the provider's prefix says nothing to the owner.
    static func modelName(_ id: String) -> String {
        id.split(separator: "/").last.map(String.init) ?? id
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: LK.Spacing.md) {
                header
                actions
                LKSearchField("Search \(profile.name)'s chats", text: $query)
                list
            }
            .padding(.horizontal, LK.Spacing.lg)
            .padding(.bottom, LK.Spacing.xxl)
            .animation(LK.Motion.respecting(reduceMotion, LK.Motion.appear), value: items.map(\.id))
        }
        .scrollDismissesKeyboard(.immediately)
        .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top > 150 } action: { _, past in
            withAnimation(LK.Motion.snap) { titleShown = past }
        }
        .background { background }
        .navigationTitle(profile.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            // The name in the bar only once the big one has scrolled away.
            ToolbarItem(placement: .principal) {
                Text(profile.name)
                    .font(LK.Typography.headline)
                    .opacity(titleShown ? 1 : 0)
                    .accessibilityHidden(!titleShown)
            }
            ToolbarItem(placement: .primaryAction) {
                Button(action: openAll) { Label("All Chats", systemImage: "clock.arrow.circlepath") }
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: continues)
        .sensoryFeedback(.impact(weight: .medium), trigger: deleted)
        .renamingChats($pendingRename, gateway: { _ in gateway }, profileId: profileId)
        .addingToProjects($addingToProject, gateway: { _ in gateway })
        .deletingChats($pendingDelete, gateway: { _ in gateway }, profileId: profileId) { chat in
            chats?.removeAll { $0.session_id == chat.session_id }
            deleted += 1
        }
        .onChange(of: gateway.deletedChats) { _, _ in
            chats?.removeAll { gateway.isDeleted($0) }
        }
        .onAppear { onScreen = true }
        .onDisappear { onScreen = false }
        .task { await gateway.loadSettings(for: profileId) }
        .task(id: searchText) {
            if chats != nil { try? await Task.sleep(nanoseconds: 300_000_000) }  // a moment after typing stops
            guard !Task.isCancelled else { return }
            await load()
        }
        .refreshable { await load() }
    }

    // MARK: - Header

    private var header: some View {
        VStack(spacing: LK.Spacing.sm) {
            LKAgentAvatar(id: profileId, palette: gateway.avatarPalettes[profileId], size: 96,
                          working: gateway.agentWorking(profileId))
            Text(profile.name)
                .font(LK.Typography.largeTitle)
                .multilineTextAlignment(.center)
            if !subtitle.isEmpty {
                Text(subtitle)
                    .font(LK.Typography.subheadline)
                    .foregroundStyle(.secondary)
                    .contentTransition(.opacity)
            }
            if let description = profile.description, !description.isEmpty {
                Text(description)
                    .font(LK.Typography.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, LK.Spacing.xs)
        .animation(LK.Motion.snap, value: subtitle)
    }

    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: LK.Spacing.md) { continueButton; newChatButton }
            VStack(spacing: LK.Spacing.md) { continueButton; newChatButton }
        }
        .padding(.vertical, LK.Spacing.sm)
    }

    private var continueButton: some View {
        Button {
            continues += 1
            continueChat()
        } label: {
            Label("Continue", systemImage: "arrow.right.circle.fill")
                .font(LK.Typography.headline)
                // Ink navy on the agent's colours: 3.2:1 or more on every palette's darkest end
                // (large bold text), 7:1+ on the light end. White fails on the light ends.
                .foregroundStyle(LK.Brand.inkText)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background(LinearGradient(colors: [look.top, look.bottom], startPoint: .leading, endPoint: .trailing),
                            in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.lkPressable)
        .accessibilityHint("Opens \(profile.name)'s \(gateway.hasMultipleChats ? "newest" : "current") chat")
    }

    private var newChatButton: some View {
        Button(action: newChat) {
            Label("New Chat", systemImage: "plus")
                .font(LK.Typography.headline)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(LK.Glass.control, in: Capsule())
        .disabled(!isConnected)
    }

    private var background: some View {
        ZStack {
            LK.Canvas.page
            LinearGradient(colors: [look.top.opacity(colorScheme == .dark ? 0.26 : 0.24), look.top.opacity(0)],
                           startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.45))
        }
        .ignoresSafeArea()
    }

    // MARK: - Chats

    private var items: [HomeFeedItem] {
        var items = (chats ?? []).filter { !gateway.isDeleted($0) }.map { chat in
            HomeFeedItem(key: key, client: gateway, chat: chat,
                         card: HomeFeed.card(chat, agentName: profile.name, on: gateway,
                                             highlighting: searchText.isEmpty ? nil : searchText),
                         live: gateway.liveKey(for: chat))
        }
        // What's on this phone before Hermes lists it.
        if searchText.isEmpty, chats != nil {
            items += HomeFeed.unlisted(key, client: gateway, agentName: profile.name, beside: items,
                                       since: more ? items.compactMap(\.card.date).min() : nil)
        }
        return LKHomeFeed.newestFirst(items, date: \.card.date)
    }

    @ViewBuilder
    private var list: some View {
        let items = self.items
        if chats == nil {
            if let failure {
                LKNotice(.warning, failure)
            } else {
                HStack { Spacer(); ProgressView(); Spacer() }.padding(.vertical, LK.Spacing.xl)
            }
        } else if items.isEmpty {
            Text(searchText.isEmpty ? "No chats with \(profile.name) yet." : "No chats with “\(searchText)”.")
                .font(LK.Typography.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, LK.Spacing.xl)
        } else {
            ForEach(LKHomeFeed.sections(items, date: \.card.date)) { section in
                LKDayHeader(section.title)
                ForEach(section.items) { item in card(item) }
            }
        }
        if chats != nil {
            Button(action: openAll) {
                HStack {
                    Label(more ? "Older chats in All Chats" : "All Chats", systemImage: "clock.arrow.circlepath")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(LK.Typography.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .font(LK.Typography.subheadline.weight(.medium))
                .foregroundStyle(LK.Palette.accent)
                .padding(14)
                .background(LK.Canvas.card.opacity(0.6), in: RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous))
            }
            .buttonStyle(.lkPressable)
            .padding(.top, LK.Spacing.xs)
        }
    }

    private func card(_ item: HomeFeedItem) -> some View {
        let zoomId = "page:" + item.id
        return Button {
            open(item, zoomId: zoomId)
        } label: {
            LKFeedCard(item.card, showsAgent: false)
        }
        .buttonStyle(.lkPressable)
        .matchedTransitionSource(id: zoomId, in: zoom)
        .contextMenu {
            if item.chat.map({ gateway.hasMultipleChats ? gateway.opensAtOnce($0) : $0.current }) ?? true {
                Button("Continue", systemImage: "arrow.right.circle") { open(item, zoomId: zoomId) }
            } else {
                Button("Read", systemImage: "text.bubble") { open(item, zoomId: zoomId) }
            }
            if let chat = item.chat {
                Button("Rename", systemImage: "pencil") { pendingRename = chat }
                if gateway.projects != nil, let target = ProjectChatTarget(chat, profileId: key.profileId) {
                    Button("Add to Project", systemImage: "folder.badge.plus") { addingToProject = target }
                }
                Button("Delete…", systemImage: "trash", role: .destructive) { pendingDelete = chat }
            }
        }
        .lkFeedScrollTransition(reduceMotion: reduceMotion)
        .transition(.opacity.combined(with: .scale(scale: 0.96)))
    }

    private func open(_ item: HomeFeedItem, zoomId: String) {
        guard gateway.hasMultipleChats else {
            if let chat = item.chat, !chat.current {
                read(chat, zoomId)
            } else {
                continues += 1
                continueChat()
            }
            return
        }
        guard let chat = item.chat else {
            continues += 1
            if let live = item.live { showChat(live) } else { continueChat() }
            return
        }
        if let live = gateway.liveKey(for: chat) {
            continues += 1
            showChat(live)
        } else if gateway.opensAtOnce(chat) {
            continues += 1
            let tap = continues
            Task {
                do {
                    let opened = try await gateway.openChat(chat.session_id, in: profileId)
                    if onScreen, tap == continues { showChat(opened) }
                } catch {
                    if onScreen, tap == continues { read(chat, zoomId) }  // e.g. it's replying elsewhere: read it
                }
            }
        } else {
            read(chat, zoomId)
        }
    }

    /// The newest page of its chats (or the ones matching the search).
    private func load() async {
        do {
            let page = try await gateway.listChats(in: profileId, query: searchText.isEmpty ? nil : searchText, limit: 40)
            chats = page.chats
            more = page.more ?? false
            failure = nil
        } catch is CancellationError {
        } catch {
            if chats == nil { failure = "Couldn't load the chats: \(error.localizedDescription)" }
        }
    }
}
