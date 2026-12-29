import SwiftUI

// Projects' sheets (docs/projects.md): Add to Project, a new project or its name and goal, and Board tasks.

/// The chat that "Add to Project" is about.
struct ProjectChatTarget: Identifiable, Equatable {
    let instanceId: String?
    let profileId: String
    let sessionId: String
    var id: String { (instanceId ?? "") + "/" + profileId + "/" + sessionId }

    var ref: ProjectChatRef { ProjectChatRef(profile_id: profileId, session_id: sessionId) }

    init(instanceId: String?, profileId: String, sessionId: String) {
        self.instanceId = instanceId
        self.profileId = profileId
        self.sessionId = sessionId
    }

    init?(_ chat: ChatSessionInfo, profileId: String? = nil) {
        guard let agent = chat.profile_id ?? profileId else { return nil }
        self.init(instanceId: chat.instance_id, profileId: agent, sessionId: chat.session_id)
    }
}

extension View {
    /// Shows "Add to Project" for `target`.
    func addingToProjects(_ target: Binding<ProjectChatTarget?>,
                          gateway: @escaping (ProjectChatTarget) -> GatewayClient?) -> some View {
        sheet(item: target) { chat in
            if let client = gateway(chat) { AddToProjectSheet(gateway: client, chat: chat) }
        }
    }
}

/// The projects, a tick on the chat's own (tap it again to take the chat out), and a new one from this chat.
struct AddToProjectSheet: View {
    @ObservedObject var gateway: GatewayClient
    let chat: ProjectChatTarget

    @Environment(\.dismiss) private var dismiss
    @State private var busy: String?
    @State private var problem: String?
    @State private var making = false
    @State private var changes = 0

    private var current: String? { gateway.project(for: chat.profileId, session: chat.sessionId)?.id }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: LK.Spacing.sm) {
                    Text("Press and hold any chat to get here")
                        .font(LK.Typography.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.bottom, LK.Spacing.xs)
                    if let problem { LKNotice(.warning, problem) }
                    ForEach(gateway.projects ?? []) { project in row(project) }
                    Button { making = true } label: {
                        HStack(spacing: LK.Spacing.md) {
                            Image(systemName: "plus").font(.body.weight(.semibold)).accessibilityHidden(true)
                            Text("New Project from This Chat").font(LK.Typography.body.weight(.semibold))
                        }
                        .lkSoftCard()
                    }
                    .buttonStyle(.lkPressable)
                    .disabled(busy != nil || !gateway.isOnline)
                }
                .padding(.horizontal, LK.Spacing.lg)
                .padding(.bottom, LK.Spacing.md)
            }
            .scrollBounceBehavior(.basedOnSize)
            .background(LK.Canvas.page.ignoresSafeArea())
            .lkBottomBar { LKPrimaryButton("Done") { dismiss() } }
            .navigationTitle("Add to Project")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .sheet(isPresented: $making) {
                ProjectEditorSheet(gateway: gateway, project: nil, chat: chat.ref) { _ in changes += 1 }
            }
            .sensoryFeedback(.success, trigger: changes)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func row(_ project: ProjectSummary) -> some View {
        let ticked = current == project.id
        return Button { choose(project, ticked: ticked) } label: {
            HStack(spacing: LK.Spacing.md) {
                Text(project.icon).font(.title3).accessibilityHidden(true)
                Text(project.name)
                    .font(LK.Typography.body.weight(.semibold))
                    .lineLimit(2)
                Spacer(minLength: 0)
                if busy == project.id {
                    ProgressView()
                } else if ticked {
                    Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(LK.Palette.accent)
                        .accessibilityHidden(true)
                }
            }
            .lkSoftCard()
            .overlay {
                RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous)
                    .strokeBorder(LK.Palette.accent.opacity(0.6), lineWidth: ticked ? 1.5 : 0)
            }
        }
        .buttonStyle(.lkPressable)
        .disabled(busy != nil || !gateway.isOnline)
        .accessibilityAddTraits(ticked ? .isSelected : [])
        .accessibilityHint(ticked ? "Takes the chat out" : "Puts the chat in")
    }

    private func choose(_ project: ProjectSummary, ticked: Bool) {
        busy = project.id
        problem = nil
        Task {
            defer { busy = nil }
            do {
                try await gateway.assignChat(chat.sessionId, in: chat.profileId, to: ticked ? nil : project.id)
                changes += 1
            } catch {
                problem = (error as? HostError)?.reason ?? error.localizedDescription
            }
        }
    }
}

/// A new project (from a chat or not), or its emoji, name and goal.
struct ProjectEditorSheet: View {
    let gateway: GatewayClient
    /// nil: a new one.
    let project: ProjectSummary?
    var chat: ProjectChatRef? = nil
    var saved: (ProjectSummary) -> Void = { _ in }

    @Environment(\.dismiss) private var dismiss
    @State private var icon = ""
    @State private var name = ""
    @State private var goal = ""
    @State private var busy = false
    @State private var problem: String?
    @FocusState private var focused: Bool
    /// "Private" switched on (a new project only): Private opens from here and makes it.
    @State private var isPrivate = false
    @State private var privateRequest: PrivateRoomRequest?

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: LK.Spacing.lg) {
                    // Chosen before anything is typed, so the keyboard never learns a private name.
                    if project == nil && gateway.hasPrivate {
                        PrivateProjectChoice(isOn: $isPrivate)
                    }
                    HStack(spacing: LK.Spacing.md) {
                        if isPrivate {
                            // Private projects have no emoji.
                            Image(systemName: "lock.fill")
                                .font(.title2)
                                .foregroundStyle(LK.Palette.accent)
                                .frame(width: 52, height: 52)
                                .background(LK.Palette.accent.opacity(0.18), in: Circle())
                                .accessibilityHidden(true)
                        } else {
                            TextField(ProjectText.defaultIcon, text: $icon)
                                .multilineTextAlignment(.center)
                                .font(.title2)
                                .frame(width: 52, height: 52)
                                .background(LK.Palette.accent.opacity(0.18), in: Circle())
                                .onChange(of: icon) { _, new in
                                    let kept = ProjectText.emoji(in: new) ?? ""
                                    if kept != new { icon = kept }
                                }
                                .accessibilityLabel("Emoji")
                        }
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
                        .lkSoftCard()
                        .onChange(of: goal) { _, new in
                            if new.count > ProjectText.maxGoal { goal = String(new.prefix(ProjectText.maxGoal)) }
                        }
                }
                .padding(LK.Spacing.lg)
                .privateTyping(isPrivate)
                // A keyboard that is already up goes on suggesting and learning: it goes, and comes back private.
                .onChange(of: isPrivate) {
                    focused = false
                    #if os(iOS)
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil,
                                                    for: nil)
                    #endif
                }
            }
            .background(LK.Canvas.page.ignoresSafeArea())
            .lkBottomBar {
                if let problem { LKNotice(.warning, problem) }
                LKPrimaryButton(project != nil ? "Save" : isPrivate ? "Make Private Project" : "Make Project") { save() }
                    .disabled(trimmed.isEmpty || busy || !gateway.isOnline)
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
                    // With a Private choice to make, the keyboard waits for a tap.
                    focused = !gateway.hasPrivate
                }
            }
        }
        .presentationDetents([.medium, .large])
        // A private name half typed: not in the app switcher, and not there for whoever picks the phone up.
        .privateLeaving(isPrivate && project == nil && privateRequest == nil) {
            focused = false
            name = ""
            goal = ""
            dismiss()
        }
        // Over this sheet, so it works however deep the sheet is; the sheet goes when Private closes.
        .privateRoom($privateRequest, onDismiss: { dismiss() }, gateway: { _ in gateway })
    }

    private func save() {
        if isPrivate && project == nil {
            let wanted = PrivateNewProject(name: trimmed, goal: goal.trimmingCharacters(in: .whitespacesAndNewlines),
                                           chat: chat)
            // Nothing of a private project stays behind in this sheet.
            focused = false
            name = ""
            goal = ""
            privateRequest = PrivateRoomRequest(creating: wanted)
            return
        }
        busy = true
        problem = nil
        let emoji = icon.isEmpty ? ProjectText.defaultIcon : icon
        let goal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            defer { busy = false }
            do {
                let result: ProjectSummary
                if let project {
                    result = try await gateway.updateProject(project.id, name: trimmed, icon: emoji, goal: goal)
                } else {
                    result = try await gateway.createProject(name: trimmed, icon: emoji, goal: goal.isEmpty ? nil : goal,
                                                             chat: chat)
                }
                dismiss()
                saved(result)
            } catch {
                problem = (error as? HostError)?.reason ?? error.localizedDescription
            }
        }
    }
}

/// Board tasks, ticked when in the project: a tap adds or removes one.
struct ProjectTaskPickerSheet: View {
    @ObservedObject var gateway: GatewayClient
    let projectId: String
    /// The project's tasks when the sheet opened.
    let tasks: [ProjectTask]

    @Environment(\.dismiss) private var dismiss
    @State private var board: KanbanBoardResult?
    @State private var picked: Set<String> = []
    @State private var handoffs: Set<String> = []
    @State private var query = ""
    @State private var found: [KanbanCard]?
    @State private var busy: String?
    @State private var problem: String?

    private var words: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Open tasks first, as the Board's lanes order them; finished ones last.
    private func listed(_ board: KanbanBoardResult) -> [KanbanCard] {
        if !words.isEmpty { return (found ?? board.tasks.filter { $0.title.localizedCaseInsensitiveContains(words) }) }
        let agents = Set(gateway.profiles.map(\.profile_id))
        return KanbanBoard.Lane.allCases.flatMap { KanbanBoard.tasks(in: $0, of: board.tasks, agents: agents) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: LK.Spacing.sm) {
                    if let problem { LKNotice(.warning, problem) }
                    if let board {
                        if board.boards.count > 1 { boards(board) }
                        LKSearchField("Search every task", text: $query).padding(.bottom, 4)
                        let cards = listed(board)
                        ForEach(cards) { card in row(card, on: board) }
                        if cards.isEmpty {
                            Text(words.isEmpty ? "No tasks on this board." : "No tasks with “\(words)”.")
                                .foregroundStyle(.secondary).padding(.vertical, LK.Spacing.xl)
                        }
                    } else if problem == nil {
                        LKLoading()
                    }
                }
                .padding(LK.Spacing.lg)
            }
            .scrollDismissesKeyboard(.immediately)
            .background(LK.Canvas.page.ignoresSafeArea())
            .navigationTitle("Add Task from Board")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .task {
                picked = Set(tasks.map(\.id))
                handoffs = Set(tasks.filter { !$0.removable }.map(\.id))
                await load(nil)
            }
            .task(id: words) {
                found = nil
                guard !words.isEmpty, let slug = board?.board else { return }
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
                found = try? await gateway.searchTasks(words, on: slug).tasks
            }
        }
    }

    private func boards(_ shown: KanbanBoardResult) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(shown.boards) { info in
                    LKChip(icon: info.icon, title: info.name, selected: info.slug == shown.board) {
                        query = ""
                        Task { await load(info.slug) }
                    }
                }
            }
        }
    }

    private func row(_ card: KanbanCard, on board: KanbanBoardResult) -> some View {
        let id = board.board + "/" + card.id
        let locked = handoffs.contains(id)
        return Button { toggle(card.id, on: board.board) } label: {
            BoardTaskCard(task: card, agent: TaskAgent(card.assignee, on: gateway),
                          statusLabel: KanbanBoard.label(card.status, in: board), query: words,
                          chosen: picked.contains(id))
                .lkSoftCard()
                .opacity(locked || busy == id ? 0.6 : 1)
        }
        .buttonStyle(.lkPressable)
        .disabled(locked || busy != nil || !gateway.isOnline)
        .accessibilityHint(locked ? "Handed off in one of the project's chats" : "")
    }

    private func load(_ slug: String?) async {
        do {
            board = try await gateway.kanbanBoard(slug)
            problem = nil
        } catch {
            problem = (error as? HostError)?.reason ?? error.localizedDescription
        }
    }

    private func toggle(_ taskId: String, on slug: String) {
        let id = slug + "/" + taskId
        let on = !picked.contains(id)
        busy = id
        problem = nil
        Task {
            defer { busy = nil }
            do {
                try await gateway.setProjectTask(projectId, board: slug, taskId: taskId, on: on)
                if on { picked.insert(id) } else { picked.remove(id) }
            } catch {
                problem = (error as? HostError)?.reason ?? error.localizedDescription
            }
        }
    }
}
