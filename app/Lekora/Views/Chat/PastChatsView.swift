import SwiftUI

/// All Chats (docs/chats.md, docs/continuity.md): an agent's conversations from every app
/// (Lekora, Desktop, Terminal, …) as Hermes keeps them, grouped Today / Yesterday / This Week /
/// Earlier, with its own search. Automated runs stay hidden unless Show Automated is on. One can
/// be read here, or continued (Hermes' own /resume), which makes it the Lekora chat.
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
    @AppStorage("showAutomatedChats") private var showAutomated = false

    private var searchText: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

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
            ForEach(LKChatSections.group(pager.chats)) { section in
                Section(section.title) {
                    ForEach(section.chats) { chat in
                        row(chat)
                            .onAppear {
                                if chat.id == pager.chats.last?.id { Task { await load(reset: false) } }
                            }
                    }
                }
            }
            if loadingMore {
                HStack { Spacer(); ProgressView(); Spacer() }
            }
        }
        .searchable(text: $query, prompt: "Search \(agentName)'s chats")
        .task(id: "\(searchText)|\(showAutomated)") {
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
                    Toggle("Show Automated", systemImage: "gearshape.2", isOn: $showAutomated)
                } label: {
                    Label("Filter", systemImage: showAutomated ? "line.3.horizontal.decrease.circle.fill"
                                                               : "line.3.horizontal.decrease.circle")
                }
                .accessibilityHint("Cron jobs, Board work, helpers and one-off runs")
            }
        }
    }

    @ViewBuilder
    private func row(_ chat: ChatSessionInfo) -> some View {
        let line = LKChatLine(LKChatLine.Content(chat, withPreview: true, highlighting: searchText), showsCount: true)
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

    /// The first page (`reset`), or the next older one while there are more.
    private func load(reset: Bool) async {
        let before = reset ? nil : pager.nextBefore
        guard reset || (before != nil && !loadingMore) else { return }
        if !reset { loadingMore = true }
        defer { loadingMore = false }
        do {
            let page = try await gateway.listChats(in: profileId, query: searchText.isEmpty ? nil : searchText,
                                                   includeAutomated: showAutomated, before: before)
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

/// All Chats' pages: the first, then older ones added as you scroll (each chat once).
struct ChatPager: Equatable {
    var chats: [ChatSessionInfo] = []
    var more = false
    var current: String?

    mutating func reset(with page: ChatSessionsData) {
        chats = []
        current = page.current
        append(page)
    }

    mutating func append(_ page: ChatSessionsData) {
        let known = Set(chats.map(\.session_id))
        chats += page.chats.filter { !known.contains($0.session_id) }
        more = (page.more ?? false) && !page.chats.isEmpty
        if let current = page.current { self.current = current }
    }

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
                Text(chat.name)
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
        .navigationTitle(chat.name)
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
        }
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
