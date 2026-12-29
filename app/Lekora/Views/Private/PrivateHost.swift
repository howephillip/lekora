import SwiftUI

// What the Private screens may know about the ordinary side of Lekora: who the agents are, and the list of
// ordinary chats (to copy one in). There is deliberately nothing here that can send a message: a private chat
// screen can't reach the ordinary send, because it is never handed anything that has one.

@MainActor
struct PrivateHost {
    struct Agent: Identifiable, Equatable {
        /// Its profile id.
        let id: String
        let name: String
        /// Its colours among the instance's agents (`GatewayClient.avatarPalettes`).
        var palette: Int? = nil
        /// The line under its name when choosing one, as in the ordinary New Chat.
        var detail: String? = nil
    }

    /// The agents that can be chosen for a new private chat.
    var agents: [Agent]
    /// Every agent, for names and colours on chats that are already there.
    var everyone: [Agent]
    /// One agent's ordinary chats, newest first, paged back with `before`. No search words: what's typed inside
    /// Private is never sent with an ordinary request.
    var listChats: (_ profileId: String, _ before: Double?) async throws -> ChatSessionsData
    /// The computer's name, said under the page's title as on Projects.
    var computer: String? = nil
    /// An agent's voice and speed, for reading a reply aloud on the iPhone.
    var voiceSettings: (_ profileId: String) -> AgentVoiceSettings = { _ in .standard }

    init(agents: [Agent], everyone: [Agent]? = nil,
         listChats: @escaping (_ profileId: String, _ before: Double?) async throws -> ChatSessionsData) {
        self.agents = agents
        self.everyone = everyone ?? agents
        self.listChats = listChats
    }

    func name(_ id: String) -> String { everyone.first { $0.id == id }?.name ?? id }
    func palette(_ id: String) -> Int? { everyone.first { $0.id == id }?.palette }

    /// A private chat as Home draws a chat. `job`: one is running in it. `project`: the chip saying which it's in.
    func card(_ chat: PrivateChat, job: Bool = false, project: String? = nil) -> LKFeedCard.Content {
        LKFeedCard.Content(
            id: chat.chat_id, agentId: chat.profile_id, palette: palette(chat.profile_id), agentName: name(chat.profile_id),
            title: PrivateWords.title(chat), preview: chat.preview.isEmpty ? nil : LKChatText.preview(chat.preview),
            app: "Lekora", source: "lekora", date: chat.updated,
            working: chat.working ? "Working…" : chat.calling ? "On a call…" : job ? "Running a job…" : nil,
            attention: chat.waiting(at: .now) > 0 ? "Needs your approval" : nil, project: project)
    }
}

extension PrivateHost {
    init(_ gateway: GatewayClient) {
        let palettes = gateway.avatarPalettes
        let agent = { (profile: ProfileData) in
            Agent(id: profile.profile_id, name: profile.name, palette: palettes[profile.profile_id])
        }
        let instance = gateway.savedHost?.instanceId ?? ""
        // The ordinary New Chat's order and words: the last one talked to first.
        let choosable = gateway.agentsByRecency.map { profile in
            var one = agent(profile)
            one.detail = NewChatPicker.detail(AgentKey(instanceId: instance, profileId: profile.profile_id),
                                              gateway, profile)
            return one
        }
        self.init(agents: choosable, everyone: gateway.profiles.map(agent),
                  listChats: { [weak gateway] profileId, before in
                      guard let gateway else { throw PrivateError.disconnected }
                      return try await gateway.listChats(in: profileId, before: before, limit: 100)
                  })
        computer = gateway.savedHost?.instanceName
        voiceSettings = { [weak gateway] in gateway?.voiceSettings[$0] ?? .standard }
    }
}

extension View {
    /// For fields where something private is typed: the keyboard neither corrects nor learns from what's typed, and
    /// Writing Tools (which can send text off the iPhone) isn't offered.
    func privateTyping(_ on: Bool = true) -> some View {
        autocorrectionDisabled(on).writingToolsBehavior(on ? .disabled : .automatic)
    }
}

/// Words said in more than one place.
enum PrivateWords {
    static let intro = "Private. Your agent can read what it remembers, but saves nothing from here. It can talk, look things up and make files."

    static func reason(_ error: Error) -> String {
        (error as? PrivateError)?.reason ?? "Something went wrong. Try again."
    }

    static func title(_ chat: PrivateChat?) -> String {
        let words = chat?.title ?? ""
        return words.isEmpty ? "New chat" : LKChatText.preview(words)
    }

    static func count(_ n: Int, _ thing: String) -> String { n == 1 ? "1 \(thing)" : "\(n) \(thing)s" }
}

/// Where someone is inside Private.
enum PrivateRoute: Hashable {
    case project(String)
    case chat(String)
}

/// The private chats, as cards, with Rename and Delete on press and hold.
struct PrivateChatList: View {
    @ObservedObject var client: PrivateClient
    let host: PrivateHost
    let chats: [PrivateChat]
    let open: (String) -> Void
    let failed: (String) -> Void
    /// The chats a job is running in.
    var jobs: Set<String> = []
    /// Which project a chat is in, where the list spans them.
    var project: (PrivateChat) -> String? = { _ in nil }

    @State private var renaming: PrivateChat?
    @State private var deleting: PrivateChat?
    @State private var title = ""

    var body: some View {
        ForEach(chats) { chat in
            Button { open(chat.chat_id) } label: {
                LKFeedCard(host.card(chat, job: jobs.contains(chat.chat_id), project: project(chat)))
            }
                .buttonStyle(.lkPressable)
                .contextMenu {
                    if client.agentDeleted(chat.chat_id) {
                        Button("Read", systemImage: "text.bubble") { open(chat.chat_id) }
                    } else {
                        Button("Continue", systemImage: "arrow.right.circle") { open(chat.chat_id) }
                    }
                    Button("Rename", systemImage: "pencil") {
                        title = chat.title
                        renaming = chat
                    }
                    Button("Delete…", systemImage: "trash", role: .destructive) { deleting = chat }
                }
        }
        .alert("Rename Chat", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }),
               presenting: renaming) { chat in
            TextField("Name", text: $title).privateTyping()
            Button("Save") { rename(chat.chat_id) }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Delete this chat?",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { chat in
            Button("Delete Chat", role: .destructive) { delete(chat.chat_id) }
        } message: { _ in
            Text("It’s erased for good.")
        }
    }

    private func rename(_ chatId: String) {
        let words = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
        guard !words.isEmpty else { return }
        Task {
            do { try await client.rename(chatId, to: words) } catch { failed(PrivateWords.reason(error)) }
        }
    }

    private func delete(_ chatId: String) {
        Task {
            do { try await client.delete(chatId) } catch { failed(PrivateWords.reason(error)) }
        }
    }
}

/// A new private project, or its emoji, name and goal.
struct PrivateNameSheet: View {
    /// nil: a new one.
    var project: PrivateProject? = nil
    /// Returns what went wrong, or nil.
    let save: (_ name: String, _ goal: String, _ icon: String) async -> String?

    @Environment(\.dismiss) private var dismiss
    @State private var icon = ""
    @State private var name = ""
    @State private var goal = ""
    @State private var busy = false
    @State private var problem: String?
    @FocusState private var focused: Bool

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: LK.Spacing.lg) {
                    HStack(spacing: LK.Spacing.md) {
                        ProjectEmojiField(icon: $icon)
                        TextField("Project name", text: $name)
                            .font(LK.Typography.title)
                            .focused($focused)
                            .onChange(of: name) { _, new in
                                if new.count > ProjectText.maxName { name = String(new.prefix(ProjectText.maxName)) }
                            }
                    }
                    .lkSoftCard()
                    TextField("Goal, in a line (optional)", text: $goal, axis: .vertical)
                        .lineLimit(2...4)
                        .onChange(of: goal) { _, new in
                            if new.count > ProjectText.maxGoal { goal = String(new.prefix(ProjectText.maxGoal)) }
                        }
                        .lkSoftCard()
                }
                .padding(LK.Spacing.lg)
            }
            .background(LK.Canvas.page.ignoresSafeArea())
            .lkBottomBar {
                if let problem { LKNotice(.warning, problem) }
                LKPrimaryButton(project == nil ? "Make Private Project" : "Save") { confirm() }
                    .disabled(trimmed.isEmpty || busy)
            }
            .navigationTitle(project == nil ? "New Project" : "Rename and Goal")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .onAppear {
                if let project {
                    icon = project.icon
                    name = project.name
                    goal = project.goal
                } else {
                    focused = true
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func confirm() {
        busy = true
        problem = nil
        Task {
            defer { busy = false }
            problem = await save(trimmed, goal.trimmingCharacters(in: .whitespacesAndNewlines),
                                 icon.isEmpty ? ProjectText.defaultIcon : icon)
            if problem == nil { dismiss() }
        }
    }
}
