import SwiftUI

// "Add Chat as Context": an ordinary chat copied into a private project, to be read there. The original stays
// where it was. The search here is done on the phone, over the chats already listed: what's typed inside Private
// is never sent with an ordinary request.

struct PrivateContextPicker: View {
    @ObservedObject var client: PrivateClient
    let host: PrivateHost
    let projectId: String
    let added: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var agent = ""
    @State private var chats: [ChatSessionInfo]?
    @State private var more = false
    @State private var loadingMore = false
    @State private var query = ""
    @State private var choosing: ChatSessionInfo?
    @State private var copying = false
    @State private var problem: String?
    @State private var done = 0

    private var shown: [ChatSessionInfo] {
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let all = chats ?? []
        guard !words.isEmpty else { return all }
        return all.filter { $0.nameInResults.localizedCaseInsensitiveContains(words)
            || ($0.preview ?? "").localizedCaseInsensitiveContains(words) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: LK.Spacing.sm) {
                    Text("A copy goes into this project, for reading. The original stays where it is.")
                        .font(LK.Typography.footnote)
                        .foregroundStyle(LK.Palette.quietText)
                        .padding(.horizontal, LK.Spacing.xs)
                    if host.agents.count > 1 { agents }
                    LKSearchField("Find a chat", text: $query).padding(.bottom, LK.Spacing.xs)
                    if let problem { LKNotice(.warning, problem) }
                    if chats != nil {
                        ForEach(shown) { chat in
                            Button { choosing = chat } label: { LKFeedCard(card(chat), showsAgent: false) }
                                .buttonStyle(.lkPressable)
                        }
                        if shown.isEmpty, !more {
                            Text(query.isEmpty ? "No chats with \(host.name(agent)) yet." : "No chats with “\(query)”.")
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, LK.Spacing.xl)
                        }
                        if more {
                            LKPillButton(loadingMore ? "Loading…" : "Show Older Chats") { Task { await older() } }
                                .disabled(loadingMore)
                                .frame(maxWidth: .infinity)
                        }
                    } else if problem == nil {
                        LKLoading()
                    } else {
                        LKPillButton("Try Again") { Task { await load() } }.frame(maxWidth: .infinity)
                    }
                }
                .padding(LK.Spacing.lg)
            }
            .scrollDismissesKeyboard(.immediately)
            .background(LK.Canvas.page.ignoresSafeArea())
            .navigationTitle("Add a Chat")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(copying) }
            }
            .overlay { if copying { LKBlockingProgress("Copying the chat…") } }
            .confirmationDialog("Add this chat to the project?",
                                isPresented: Binding(get: { choosing != nil }, set: { if !$0 { choosing = nil } }),
                                titleVisibility: .visible, presenting: choosing) { chat in
                Button("Add a Copy") { copy(chat) }
            } message: { chat in
                Text("“\(LKChatText.preview(chat.nameInResults))” stays in All Chats too. Delete it there if you don’t want it seen.")
            }
        }
        .interactiveDismissDisabled(copying)
        .sensoryFeedback(.success, trigger: done)
        .task(id: agent) {
            if agent.isEmpty {
                agent = host.agents.first?.id ?? ""
            } else {
                await load()
            }
        }
    }

    private var agents: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(host.agents) { one in
                    LKChip(title: one.name, selected: one.id == agent) {
                        guard one.id != agent else { return }
                        chats = nil
                        more = false
                        agent = one.id
                    }
                }
            }
        }
    }

    private func card(_ chat: ChatSessionInfo) -> LKFeedCard.Content {
        LKFeedCard.Content(
            id: chat.id, agentId: agent, palette: host.palette(agent), agentName: host.name(agent),
            title: LKChatText.preview(chat.nameInResults),
            preview: chat.title != nil ? chat.preview.map(LKChatText.preview) : nil,
            app: chat.sourceTag, source: chat.source, date: chat.lastDate)
    }

    private func load() async {
        let asked = agent
        problem = nil
        guard !asked.isEmpty else {
            chats = []
            return
        }
        do {
            let page = try await host.listChats(asked, nil)
            guard asked == agent else { return }
            chats = page.chats
            more = page.more ?? false
        } catch {
            guard asked == agent, !Task.isCancelled else { return }
            problem = (error as? HostError)?.reason ?? PrivateWords.reason(error)
        }
    }

    private func older() async {
        let asked = agent
        guard !loadingMore, let oldest = chats?.compactMap({ $0.last_at ?? $0.started_at }).min() else { return }
        loadingMore = true
        defer { loadingMore = false }
        do {
            let page = try await host.listChats(asked, oldest)
            guard asked == agent else { return }
            let have = Set((chats ?? []).map(\.session_id))
            let fresh = page.chats.filter { !have.contains($0.session_id) }
            chats = (chats ?? []) + fresh
            more = (page.more ?? false) && !page.chats.isEmpty
        } catch {
            problem = (error as? HostError)?.reason ?? PrivateWords.reason(error)
        }
    }

    private func copy(_ chat: ChatSessionInfo) {
        copying = true
        problem = nil
        let from = agent
        Task {
            defer { copying = false }
            do {
                try await client.copyChat(sessionId: chat.session_id, of: from, into: projectId)
                done += 1
                added()
                dismiss()
            } catch {
                problem = PrivateWords.reason(error)
            }
        }
    }
}
