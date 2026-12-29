import SwiftUI

/// One project (docs/projects.md): what it is, who's on it, what waits for you, and its chats, tasks and files.
struct ProjectPageView: View {
    enum Tab: String, CaseIterable {
        case chats = "Chats"
        case tasks = "Tasks"
        case files = "Files"
    }

    @ObservedObject var gateway: GatewayClient
    @ObservedObject var hosts: HostsModel
    let projectId: String
    /// An agent's Lekora chat.
    let openChat: (String) -> Void
    /// Another chat, to read (and Continue Here).
    let read: (ChatSessionInfo) -> Void

    @State private var detail: ProjectDetail?
    @State private var failure: String?
    @State private var tab = Tab.chats
    @State private var toast: LKToast?
    @State private var editing: ProjectSummary?
    @State private var addingTask = false
    @State private var confirmingDelete = false
    @State private var shownTask: TaskRef?
    @State private var pickingAgent = false
    @State private var startingWith: String?
    /// A past chat is being opened; nothing else is tapped meanwhile.
    @State private var openingChat = false
    @State private var onScreen = false
    /// The agent whose work a new chat would stop: asked about first.
    @State private var workInTheWay: String?
    @State private var trouble: String?
    /// Send Project…
    @State private var preparing = false
    @State private var sendingProject: Task<Void, Never>?
    @State private var package: ProjectPackage?
    @State private var partial: (package: ProjectPackage, missing: [String])?
    @State private var pendingDelete: ChatSessionInfo?
    @State private var pendingRename: ChatSessionInfo?
    @State private var adding: ProjectChatTarget?
    @State private var opened: FilesToView?
    @State private var opening: String?
    /// Adding your own files (ProjectAdding.swift).
    @ObservedObject private var uploads = ProjectUploads.shared
    @State private var fileRequest = ProjectAddRequest()
    /// The project turned out to be gone when asked for.
    @State private var missing = false
    @State private var openedDocument: ProjectDocument?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize

    private struct TaskRef: Hashable {
        let board: String
        let id: String
    }

    /// The list's word for it is the newer one; the page's own until then.
    private var project: ProjectSummary? {
        gateway.projects?.first { $0.id == projectId } ?? detail?.project
    }

    /// Deleted, here or on another phone.
    private var gone: Bool {
        missing || gateway.projects.map { all in !all.contains { $0.id == projectId } } ?? false
    }

    /// The page closes only once the text editor has: what's typed in it isn't pulled away.
    private var leaving: Bool { gone && fileRequest.note == nil }

    private var connected: Bool { gateway.isOnline }

    private var uploadKey: ProjectKey {
        ProjectKey(instanceId: gateway.savedHost?.instanceId ?? "", projectId: projectId)
    }

    /// The page with what the Files tab needs.
    private var filesPage: some View {
        page
            .addingProjectFiles($fileRequest, to: uploadKey, gateway: gateway,
                                changed: { Task { await load() } }, failed: { trouble = $0 })
            .onChange(of: uploads.finished(in: uploadKey)) { _, done in if !done.isEmpty { Task { await load() } } }
            // Also on the way back to the page: what went wrong meanwhile is said, not lost.
            .onChange(of: uploads.failures(in: uploadKey), initial: true) { old, now in
                guard now > 0, now >= old, tab != .files else { return }
                toast = LKToast(text: now == 1 ? "A file wasn't added. See Files." : "\(now) files weren't added. See Files.")
            }
            // A document changed (its agent, another phone): its row says so.
            .onChange(of: gateway.artifactVersions) { _, _ in Task { await load() } }
            #if os(iOS)
            .fullScreenCover(item: $openedDocument, onDismiss: { Task { await load() } }) { document in
                ArtifactViewer(gateway: gateway, profileId: document.profile_id, artifactId: document.artifact_id,
                               agentName: gateway.agentName(document.profile_id), title: document.title,
                               sent: {
                                   let answersIn = gateway.hasMultipleChats ? "a chat in this project" : "its Lekora chat"
                                   toast = LKToast(text: "\(gateway.agentName(document.profile_id)) answers in \(answersIn)")
                               },
                               chatForRequests: { chat(for: document) })
            }
            #endif
    }

    var body: some View {
        filesPage
            .navigationTitle("")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if let project {
                    ToolbarItem(placement: .primaryAction) { menu(project) }
                }
            }
            .lkBottomBar {
                if project != nil {
                    LKPrimaryButton("New Chat in This Project", systemImage: "square.and.pencil") { newChat() }
                        .disabled(!connected || startingWith != nil || gateway.enabledProfiles.isEmpty)
                }
            }
            // Again when the connection is back, and when the instance says something changed.
            .task(id: "\(connected)|\(gateway.projectChanges)|\(gateway.kanbanChanges)") {
                guard connected else { return }
                if detail != nil {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    guard !Task.isCancelled else { return }
                }
                await load()
            }
            .onChange(of: gone, initial: true) { _, gone in if gone { uploads.forget(uploadKey) } }
            .onChange(of: leaving, initial: true) { _, leaving in
                guard leaving else { return }
                ProjectPending.standard.forgetNotes(instanceId: uploadKey.instanceId, projectId: projectId)
                dismiss()
            }
            .navigationDestination(item: $shownTask) { task in
                TaskDetailView(gateway: gateway, boardSlug: task.board, taskId: task.id, board: nil)
            }
            .sheet(item: $editing) { ProjectEditorSheet(gateway: gateway, project: $0) }
            .sheet(isPresented: $addingTask, onDismiss: { Task { await load() } }) {
                ProjectTaskPickerSheet(gateway: gateway, projectId: projectId, tasks: detail?.tasks ?? [])
            }
            .sheet(isPresented: $pickingAgent) {
                NewChatPicker(agents: hosts.agentsByRecency.filter { $0.client === gateway }, hosts: hosts) { key in
                    pickingAgent = false
                    start(key.profileId)
                }
            }
            #if os(iOS)
            .sheet(item: $package) { ProjectShareSheet(package: $0).presentationDetents([.medium, .large]) }
            #endif
            .addingToProjects($adding, gateway: { _ in gateway })
            .onChange(of: adding) { old, now in if old != nil, now == nil { Task { await load() } } }
            .renamingChats($pendingRename, gateway: { _ in gateway }) { _, _ in Task { await load() } }
            .deletingChats($pendingDelete, gateway: { _ in gateway }) { _ in Task { await load() } }
            .fileViewer($opened)
            .letsGo(of: $opening, elsewhere: [editing != nil, addingTask, confirmingDelete, pickingAgent,
                                              fileRequest.isShowing, openedDocument != nil])
            .lkToast($toast)
            .confirmationDialog("Delete \(project?.name ?? "this project")?", isPresented: $confirmingDelete,
                                titleVisibility: .visible) {
                Button("Delete Project", role: .destructive) { delete() }
            } message: {
                Text(detail?.files.contains(where: \.isAdded) == true
                     ? "Only the project goes. Its chats, tasks and files stay. Files you added to it will no longer show in the app."
                     : "Only the project goes. Its chats, tasks and files stay.")
            }
            .alert("\(workInTheWay.map(gateway.agentName) ?? "The agent") is still working",
                   isPresented: Binding(get: { workInTheWay != nil }, set: { if !$0 { workInTheWay = nil } }),
                   presenting: workInTheWay) { profileId in
                Button("Stop and Start New", role: .destructive) { start(profileId, stoppingWork: true) }
                Button("Keep Working", role: .cancel) {}
            } message: { _ in
                Text("A new chat stops what it's doing. The chat stays in All Chats.")
            }
            .alert("That didn't work", isPresented: Binding(get: { trouble != nil }, set: { if !$0 { trouble = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(trouble ?? "")
            }
            .alert("Some files couldn't be fetched",
                   isPresented: Binding(get: { partial != nil }, set: { if !$0 { partial = nil } }),
                   presenting: partial) { held in
                Button("Send Without Them") { package = held.package }
                Button("Cancel", role: .cancel) {}
            } message: { held in
                Text(held.missing.joined(separator: ", "))
            }
            .overlay {
                if let startingWith { LKBlockingProgress("Starting a new chat with \(startingWith)…") }
                if preparing { LKBlockingProgress("Getting the files…", cancel: cancelSending) }
                if openingChat { LKBlockingProgress("Opening the chat…") }
            }
            .onAppear { onScreen = true }
            .onDisappear { onScreen = false }
    }

    @ViewBuilder
    private var page: some View {
        if let project {
            LKPage(spacing: LK.Spacing.md) {
                header(project)
                if let need = detail?.needs.first { needsCard(need, more: (detail?.needs.count ?? 1) - 1) }
                if let detail {
                    Picker("Show", selection: $tab) {
                        ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    switch tab {
                    case .chats: chats(detail)
                    case .tasks: tasks(detail)
                    case .files: files(detail)
                    }
                } else if !connected {
                    LKEmpty.notConnected("This project is", gateway.savedHost?.instanceName)
                } else if let failure {
                    LKEmpty.failed("Couldn't Load This Project", failure) { Task { await load() } }
                } else {
                    LKLoading()
                }
            }
            .refreshable { await load() }
        } else {
            LKPage {
                if !connected {
                    LKEmpty.notConnected("This project is", gateway.savedHost?.instanceName)
                } else if let failure {
                    LKEmpty.failed("Couldn't Load This Project", failure) { Task { await load() } }
                } else {
                    LKLoading()
                }
            }
        }
    }

    // MARK: - The top

    private func header(_ project: ProjectSummary) -> some View {
        VStack(alignment: .leading, spacing: LK.Spacing.xs) {
            Text(project.icon).font(.system(size: 44)).accessibilityHidden(true)
            Text(project.name)
                .font(LK.Typography.largeTitle)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if !project.goal.isEmpty {
                Text(project.goal).font(LK.Typography.callout).foregroundStyle(.secondary)
            }
            if hosts.hasSeveral {
                Text("On \(gateway.savedHost?.instanceName ?? "Hermes")")
                    .font(LK.Typography.caption).foregroundStyle(.secondary)
            }
            LKFlow(spacing: LK.Spacing.md, lineSpacing: LK.Spacing.sm) {
                if !project.agents.isEmpty { faces(project.agents) }
                if project.tasks_total > 0 {
                    Text("\(project.tasks_done) of \(project.tasks_total) tasks done")
                        .font(LK.Typography.captionStrong)
                        .foregroundStyle(LK.Palette.accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(LK.Palette.accent.opacity(0.13), in: Capsule())
                }
            }
            .padding(.top, LK.Spacing.sm)
        }
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func faces(_ agents: [String]) -> some View {
        HStack(spacing: LK.Spacing.sm) {
            HStack(spacing: -10) {
                ForEach(agents.prefix(5), id: \.self) { id in
                    LKAgentAvatar(id: id, palette: gateway.avatarPalettes[id], size: 28)
                        .padding(2)
                        .background(LK.Canvas.page, in: Circle())
                }
            }
            .accessibilityHidden(true)
            Text(agents.count == 1 ? gateway.agentName(agents[0]) : "\(agents.count) agents")
                .font(LK.Typography.subheadline)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func needsCard(_ need: ProjectNeed, more: Int) -> some View {
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            LKTag("Needs you", tint: LK.Palette.warning)
            Text(need.title).font(LK.Typography.headline).fixedSize(horizontal: false, vertical: true)
            if let words = need.detail, !words.isEmpty {
                Text(words).font(LK.Typography.subheadline).foregroundStyle(.secondary).lineLimit(4)
            }
            Button { answer(need) } label: {
                Text("Answer")
                    .font(LK.Typography.subheadline.weight(.semibold))
                    .foregroundStyle(LK.Palette.accent)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(LK.Palette.accent.opacity(0.13), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.lkPressable)
            if more > 0 {
                Text("\(more) more waiting after this")
                    .font(LK.Typography.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            }
        }
        .lkSoftCard()
        .overlay {
            RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous)
                .strokeBorder(LK.Palette.warning.opacity(0.5), lineWidth: 1)
        }
    }

    // MARK: - Chats

    /// Whether it opens as a chat (else it's read first).
    private func isCurrent(_ chat: ChatSessionInfo) -> Bool {
        if gateway.hasMultipleChats { return gateway.opensAtOnce(chat) }
        guard let profileId = chat.profile_id, let now = gateway.currentChat[profileId] else { return chat.current }
        return now == chat.session_id
    }

    @ViewBuilder
    private func chats(_ detail: ProjectDetail) -> some View {
        let shown = detail.chats.filter { !gateway.isDeleted($0) }
        // New chats here with something written and nothing sent: the instance doesn't have them yet.
        let drafts = gateway.draftOnlyChats(in: projectId)
        ForEach(drafts, id: \.self) { key in draftCard(key) }
        if shown.isEmpty, drafts.isEmpty {
            LKEmpty("No Chats Yet", "Start one below, or press and hold any chat and choose Add to Project.",
                    symbol: "bubble.left.and.bubble.right")
        } else {
            ForEach(shown) { chat in chatCard(chat) }
        }
    }

    private func draftCard(_ key: String) -> some View {
        let agent = ChatKey.agent(of: key)
        var content = HomeFeed.draftCard(key, of: AgentKey(instanceId: uploadKey.instanceId, profileId: agent),
                                         agentName: gateway.agentName(agent), on: gateway)
        content.project = nil
        return Button { openChat(key) } label: {
            LKFeedCard(content)
        }
        .buttonStyle(.lkPressable)
    }

    /// Where requests about a document go: the chat its conversation is on, else a new chat in this project.
    private func chat(for document: ProjectDocument) -> String {
        gateway.liveChatKey(onSession: document.session_id, of: document.profile_id)
            ?? gateway.newChat(with: document.profile_id, projectId: projectId, show: false)
            ?? document.profile_id
    }

    private func chatCard(_ chat: ChatSessionInfo) -> some View {
        var content = HomeFeed.card(chat, agentName: chat.profile_id.map(gateway.agentName) ?? "Agent", on: gateway)
        content.project = nil  // they're all in this one
        return Button { open(chat) } label: {
            LKFeedCard(content)
        }
        .buttonStyle(.lkPressable)
        .contextMenu {
            if isCurrent(chat) {
                Button("Continue", systemImage: "arrow.right.circle") { open(chat) }
            } else {
                Button("Read", systemImage: "text.bubble") { open(chat) }
            }
            Button("Rename", systemImage: "pencil") { pendingRename = chat }
            if let target = ProjectChatTarget(chat) {
                Button("Add to Project", systemImage: "folder.badge.plus") { adding = target }
            }
            Button("Delete…", systemImage: "trash", role: .destructive) { pendingDelete = chat }
        }
    }

    private func open(_ chat: ChatSessionInfo) {
        guard gateway.hasMultipleChats else {
            if isCurrent(chat), let profileId = chat.profile_id { openChat(profileId) } else { read(chat) }
            return
        }
        if let live = gateway.liveKey(for: chat) {
            openChat(live)
        } else if gateway.opensAtOnce(chat), let profileId = chat.profile_id {
            guard !openingChat else { return }
            openingChat = true
            Task {
                defer { openingChat = false }
                do {
                    let opened = try await gateway.openChat(chat.session_id, in: profileId)
                    if onScreen { openChat(opened) }
                } catch {
                    if onScreen { read(chat) }  // e.g. it's replying elsewhere: read it
                }
            }
        } else {
            read(chat)
        }
    }

    // MARK: - Tasks

    @ViewBuilder
    private func tasks(_ detail: ProjectDetail) -> some View {
        if detail.tasks.isEmpty {
            LKEmpty("No Tasks Yet", "Add one from the Board in the “…” menu. Work handed off in the project's chats shows by itself.",
                    symbol: "checklist")
        } else {
            ForEach(detail.tasks) { task in taskRow(task) }
        }
    }

    private func taskRow(_ task: ProjectTask) -> some View {
        let status: String
        let label: String
        switch task.status {
        case "done": (status, label) = ("done", "Done")
        case "working": (status, label) = ("running", "Working")
        case "blocked": (status, label) = ("blocked", "Needs You")
        default: (status, label) = ("ready", "Up Next")
        }
        return Button { shownTask = TaskRef(board: task.board, id: task.task_id) } label: {
            HStack(alignment: .top, spacing: LK.Spacing.md) {
                TaskAgentAvatar(agent: TaskAgent(task.profile_id, on: gateway), working: task.status == "working")
                VStack(alignment: .leading, spacing: 6) {
                    Text(task.title).font(LK.Typography.body.weight(.semibold)).lineLimit(3)
                        .multilineTextAlignment(.leading)
                    if let words = task.detail, !words.isEmpty {
                        Text(LKChatText.preview(words)).font(LK.Typography.subheadline).foregroundStyle(.secondary)
                            .lineLimit(2).multilineTextAlignment(.leading)
                    }
                    TaskStatusPill(status: status, label: label)
                }
                Spacer(minLength: 0)
            }
            .lkSoftCard()
            .accessibilityElement(children: .combine)
        }
        .buttonStyle(.lkPressable)
        .contextMenu {
            if task.removable {
                Button("Remove from Project", systemImage: "minus.circle") { remove(task) }
                    .disabled(!connected)
            }
        }
    }

    private func remove(_ task: ProjectTask) {
        Task {
            do {
                try await gateway.setProjectTask(projectId, board: task.board, taskId: task.task_id, on: false)
                await load()
            } catch {
                trouble = reason(error)
            }
        }
    }

    // MARK: - Files

    @ViewBuilder
    private func files(_ detail: ProjectDetail) -> some View {
        let documents = detail.documents ?? []
        let coming = uploads.rows(in: uploadKey, listed: detail.files)
        if detail.can_add_files == true {
            ProjectAddMenu(request: $fileRequest).disabled(!connected)
        }
        ForEach(coming) { item in
            ProjectUploadRow(item: item, connected: connected, asksFirst: uploads.asksBeforeRemoving(item),
                             retry: connected && uploads.canRetry(item) ? { uploads.retry(item, through: gateway) } : nil,
                             remove: { uploads.clear([item.id]) })
        }
        if !documents.isEmpty {
            // Headings only when there are both kinds to tell apart.
            if !detail.files.isEmpty { LKSectionTitle("Documents").accessibilityAddTraits(.isHeader) }
            ForEach(documents) { document in
                ProjectDocumentRow(document: document, agent: gateway.agentName(document.profile_id)) {
                    openedDocument = document
                }
            }
        }
        if !detail.files.isEmpty {
            if !documents.isEmpty { LKSectionTitle("Files").accessibilityAddTraits(.isHeader) }
            ForEach(detail.files) { file in fileRow(file, among: detail.files) }
        } else if documents.isEmpty, coming.isEmpty {
            LKEmpty("No Files Yet", emptyFilesWords(canAdd: detail.can_add_files == true), symbol: "doc")
        }
    }

    private func emptyFilesWords(canAdd: Bool) -> String {
        guard canAdd else { return "Files sent in the project's chats show here." }
        return "Tap Add for a file, a photo or a new text file. Google Drive, Dropbox and Box show under Choose Files "
            + "once their apps are on your iPhone and switched on in Files. Documents and files from the project's "
            + "chats show here by themselves."
    }

    private func fileRow(_ file: ProjectFile, among all: [ProjectFile]) -> some View {
        let shown = FileToView(file.file)
        let who = file.isAdded ? "Added by you" : file.by_user == true ? "You" : file.profile_id.map(gateway.agentName)
        let when = file.at.map { LKTime.listLabel(Date(timeIntervalSince1970: $0)) }
        let spoken: [String?] = file.isAdded ? [shown.spoken(), "added by you", when] : [shown.spoken(by: who), when]
        return Button { open(file, among: all) } label: {
            LKFileRowLayout(spacing: LK.Spacing.md) {
                FilePicture(file: shown, instance: gateway.savedHost?.instanceId, side: 40, tint: LK.Palette.accent,
                            busy: opening == shown.id, ready: connected) { _ in await gateway.pictureFile(file.file) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(file.name).font(LK.Typography.subheadline.weight(.semibold))
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 2).truncationMode(.middle)
                    Text([shown.words(by: who), when].compactMap { $0 }.joined(separator: " · "))
                        .font(LK.Typography.caption).foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.leading)
            }
            .lkSoftCard(padding: 12)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spoken.compactMap { $0 }.joined(separator: ", "))
        }
        .buttonStyle(.lkPressable)
        .accessibilityHint(file.isAdded && file.isEditableText && connected ? "Opens it to edit" : "Opens it")
        .contextMenu {
            // Files sent in chats are part of their chat: only your own can be changed or taken off.
            if file.isAdded {
                if file.isEditableText {
                    Button("Edit", systemImage: "square.and.pencil") { fileRequest.note = ProjectNoteTarget(file: file) }
                        .disabled(!connected)
                }
                Button("Remove from Project", systemImage: "minus.circle", role: .destructive) { fileRequest.removing = file }
                    .disabled(!connected)
            }
        }
    }

    private func open(_ file: ProjectFile, among all: [ProjectFile]) {
        // Your own words open ready to change; everything else opens to read.
        if file.isAdded, file.isEditableText, connected {
            fileRequest.note = ProjectNoteTarget(file: file)
            return
        }
        let client = gateway
        let views = FilesToView(files: all.map { FileToView($0.file) }, first: FileToView(file.file).id) { wanted in
            guard let found = all.first(where: { FileToView($0.file).id == wanted.id }) else {
                throw HostError(code: "UNKNOWN_FILE", reason: "This file isn't here any more.")
            }
            return try await client.fileURL(for: found.file)
        }
        views.open(in: $opened, waiting: $opening, here: gateway.cachedFileURL(file.file) != nil) { error in
            toast = LKToast(text: "Couldn't open \(file.name): \(error.localizedDescription)")
        }
    }

    // MARK: - Actions

    private func menu(_ project: ProjectSummary) -> some View {
        Menu {
            Button("Rename and Goal", systemImage: "pencil") { editing = project }.disabled(!connected)
            Button("Add Task from Board", systemImage: "checklist") { addingTask = true }.disabled(!connected || detail == nil)
            Button("Send Project…", systemImage: "square.and.arrow.up") { send() }.disabled(!connected || preparing)
            Divider()
            Button("Delete Project…", systemImage: "trash", role: .destructive) { confirmingDelete = true }.disabled(!connected)
        } label: {
            Label("More", systemImage: "ellipsis")
        }
        .menuOrder(.fixed)
    }

    private func reason(_ error: Error) -> String {
        (error as? HostError)?.reason ?? error.localizedDescription
    }

    private func load() async {
        // Finished before asking, so the answer lists them: their rows can go.
        let finished = uploads.finished(in: uploadKey)
        do {
            let fresh = try await gateway.projectDetail(projectId)
            guard !Task.isCancelled else { return }
            withAnimation(LK.Motion.respecting(reduceMotion, LK.Motion.appear)) {
                detail = fresh
                uploads.clear(finished.union(uploads.landed(in: uploadKey, listed: fresh.files)))
            }
            failure = nil
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            if (error as? HostError)?.code == "UNKNOWN_PROJECT" { return missing = true }
            if detail == nil {
                failure = reason(error)
            } else {
                toast = LKToast(text: "Couldn't refresh: \(reason(error))")
            }
        }
    }

    private func answer(_ need: ProjectNeed) {
        if need.kind == "task" {
            if let board = need.board, let id = need.task_id { shownTask = TaskRef(board: board, id: id) }
            return
        }
        guard let profileId = need.profile_id else { return }
        if let session = need.session_id,
           let chat = detail?.chats.first(where: { $0.profile_id == profileId && $0.session_id == session }) {
            open(chat)
        } else {
            openChat(gateway.newestChat(of: profileId))
        }
    }

    private func newChat() {
        let agents = gateway.enabledProfiles
        if agents.count == 1, let only = agents.first {
            start(only.profile_id)
        } else {
            pickingAgent = true
        }
    }

    private func start(_ profileId: String, stoppingWork: Bool = false) {
        // Beside the agent's other chats, at once: nothing stops (docs/multiple-chats.md).
        if let chat = gateway.newChat(with: profileId, projectId: projectId) { return openChat(chat) }
        guard startingWith == nil else { return }
        startingWith = gateway.agentName(profileId)
        Task {
            defer { startingWith = nil }
            do {
                try await gateway.startNewChat(in: profileId, project: projectId, stoppingWork: stoppingWork)
                openChat(profileId)
            } catch is NewChatWouldStopWork {
                workInTheWay = profileId
            } catch {
                trouble = reason(error)
            }
        }
    }

    private func delete() {
        Task {
            do {
                try await gateway.deleteProject(projectId)  // `gone` closes the page
            } catch {
                trouble = reason(error)
            }
        }
    }

    /// Fetches the files and documents to the phone, then the share sheet.
    private func send() {
        preparing = true
        sendingProject = Task {
            // Cancelled: the overlay is gone already, and another send may have begun.
            defer { if !Task.isCancelled { preparing = false } }
            do {
                let fresh = try await gateway.projectDetail(projectId)
                try Task.checkCancellation()
                detail = fresh
                var files: [URL] = []
                var missing: [(id: String, name: String)] = []
                for file in fresh.files {
                    do {
                        files.append(try await gateway.fileURL(for: file.file))
                    } catch {
                        missing.append((file.file_id, file.name))
                    }
                    try Task.checkCancellation()
                }
                let folder = try ProjectSharing.documentsFolder()
                for document in fresh.documents ?? [] {
                    do {
                        let latest = try await gateway.artifact(document.artifact_id, in: document.profile_id)
                        try Task.checkCancellation()
                        files.append(try ProjectSharing.documentFile(latest, in: folder))
                    } catch {
                        missing.append((document.id, document.title))
                    }
                    try Task.checkCancellation()
                }
                let text = ProjectSharing.summary(of: fresh, without: Set(missing.map { $0.id }), agentName: gateway.agentName)
                let made = ProjectPackage(name: fresh.project.name, text: text,
                                          summaryFile: try ProjectSharing.summaryFile(text, named: fresh.project.name),
                                          files: files)
                if missing.isEmpty { package = made } else { partial = (made, missing.map { $0.name }) }
            } catch {
                if !Task.isCancelled { trouble = reason(error) }
            }
        }
    }

    private func cancelSending() {
        sendingProject?.cancel()
        preparing = false
    }
}

/// The side menu's Projects page: every project on the instance, the one changed last first, and New Project.
struct ProjectsView: View {
    @ObservedObject var gateway: GatewayClient
    let zoom: Namespace.ID
    let instanceId: String
    let open: (String) -> Void
    let create: () -> Void

    private var projects: [ProjectSummary] {
        (gateway.projects ?? []).sorted { ($0.updated_at ?? 0) > ($1.updated_at ?? 0) }
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            LKPage(bottom: 96) {
                if !projects.isEmpty {
                    ForEach(projects) { project in
                        Button { open(project.id) } label: { ProjectCardView(project: project, wide: true) }
                            .buttonStyle(.lkPressable)
                            .matchedTransitionSource(id: AgentsHomeView.projectZoomId(
                                ProjectKey(instanceId: instanceId, projectId: project.id)), in: zoom)
                    }
                } else if gateway.projects != nil {
                    LKEmpty("No Projects Yet", "A project keeps its chats, tasks and files together.", symbol: "folder",
                            button: gateway.isOnline ? "New Project" : nil, action: create)
                } else if !gateway.isOnline {
                    LKEmpty.notConnected("Your projects are", gateway.savedHost?.instanceName)
                } else {
                    LKLoading()
                }
            }
            if !projects.isEmpty {
                LKComposeButton("New Project", symbol: "plus", action: create)
                    .disabled(!gateway.isOnline)
                    .padding(LK.Spacing.xl)
            }
        }
        .background(LK.Canvas.page.ignoresSafeArea())
        .navigationTitle("Projects")
        .navigationSubtitle(gateway.savedHost?.instanceName ?? "")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: gateway.isOnline) { await gateway.loadProjects() }
    }
}
