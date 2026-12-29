import SwiftUI
import PhotosUI
import ImageIO

// One private project, laid out as an ordinary project's page (`ProjectPageView`): the same top, the same Chats,
// Jobs (its Tasks) and Files, the same menus and words. What's missing is what privacy rules out: nothing is sent
// out of Private, and nothing is kept on the phone. There is no "Stop Being Private": a project is private because
// it was made that way.

struct PrivateProjectPage: View {
    enum Tab: String, CaseIterable {
        case chats = "Chats"
        case jobs = "Jobs"
        case files = "Files"
    }

    @ObservedObject var client: PrivateClient
    @ObservedObject private var jobs: PrivateJobModel
    @ObservedObject private var uploads: PrivateUploads
    let host: PrivateHost
    let projectId: String
    @Binding var path: [PrivateRoute]
    /// Held by the room, so a lock on the way to another app comes back to the same tab.
    @Binding var tab: Tab
    @State private var failure: String?
    @State private var jobsFailure: String?
    @State private var toast: LKToast?
    @State private var editing: PrivateProject?
    @State private var confirmingDelete = false
    @State private var pickingAgent = false
    @State private var addingChat = false
    @State private var makingJob = false
    @State private var shownJob: String?
    /// The ordinary Add menu's asks: files, photos, camera, a new text file.
    @State private var request = ProjectAddRequest()
    @State private var note: PrivateNoteTarget?
    @State private var photos: [PhotosPickerItem] = []
    @State private var opened: PrivateFile?
    @State private var removing: PrivateFile?

    init(client: PrivateClient, host: PrivateHost, projectId: String, path: Binding<[PrivateRoute]>,
         tab: Binding<Tab>) {
        self.client = client
        jobs = client.jobs
        uploads = client.uploads
        self.host = host
        self.projectId = projectId
        _path = path
        _tab = tab
    }

    private var project: PrivateProject? { client.project(projectId) }
    private var chats: [PrivateChat] { client.chats(in: projectId) }
    /// The one changed last first, as an ordinary project lists them.
    private var files: [PrivateFile]? {
        client.projectFiles[projectId].map { $0.sorted { ($0.changed ?? .distantPast) > ($1.changed ?? .distantPast) } }
    }
    private var hasJobs: Bool { client.capabilities.contains(PrivateJobModel.capability) }
    /// Just unlocked, it isn't known yet whether there are jobs: a Jobs tab being come back to stays.
    private var noJobs: Bool { client.loaded && !hasJobs }
    private var tabs: [Tab] { hasJobs || (!noJobs && tab == .jobs) ? Tab.allCases : [.chats, .files] }
    private var gone: Bool { client.loaded && project == nil }
    /// The page closes only once the text editor has: what's typed in it isn't pulled away.
    private var leaving: Bool { gone && note == nil }

    var body: some View {
        page
            .onChange(of: leaving, initial: true) { _, leaving in
                // Deleted, here or on another phone.
                guard leaving else { return }
                uploads.forget(projectId)
                path.removeAll()
            }
            .navigationDestination(item: $shownJob) { id in
                PrivateJobPage(model: jobs, client: client, host: host, jobId: id)
            }
            .sheet(item: $editing) { project in
                PrivateNameSheet(project: project) { name, goal in
                    do {
                        try await client.updateProject(projectId, name: name, goal: goal)
                        return nil
                    } catch {
                        return PrivateWords.reason(error)
                    }
                }
            }
            .sheet(isPresented: $makingJob) {
                PrivateJobEditor(model: jobs, client: client, host: host, projectId: projectId) { job in
                    tab = .jobs
                    shownJob = job.id
                }
            }
            .sheet(isPresented: $pickingAgent) {
                PrivateAgentPicker(agents: host.agents) { agent in
                    pickingAgent = false
                    start(agent)
                }
            }
            .sheet(isPresented: $addingChat) {
                PrivateContextPicker(client: client, host: host, projectId: projectId) {
                    tab = .files
                    toast = LKToast(text: "Chat added")
                }
            }
            .sheet(item: $note) { PrivateNoteEditor(client: client, projectId: projectId, file: $0.file) }
            .sheet(item: $opened) { PrivateFileViewer(client: client, file: $0) }
            .choosingFiles(isPresented: $request.files) { result in
                switch result {
                case .success(let urls): uploads.add(urls.map { .file($0) }, to: projectId)
                case .failure(let error): toast = LKToast(text: error.localizedDescription)
                }
            }
            .photosPicker(isPresented: $request.photos, selection: $photos, matching: .any(of: [.images, .videos]))
            .onChange(of: photos) { _, items in
                guard !items.isEmpty else { return }
                photos = []
                uploads.add(items.enumerated().map { .photo($0.element, index: $0.offset) }, to: projectId)
            }
            #if os(iOS)
            .fullScreenCover(isPresented: $request.camera) {
                CameraPicker { image in
                    do {
                        uploads.add([.picked(try PrivatePicked.camera(image))], to: projectId)
                    } catch {
                        uploads.fail("Photo", PrivatePicked.words(error), in: projectId)
                    }
                }
                .ignoresSafeArea()
            }
            #endif
            .onChange(of: request.note?.id) { _, asked in
                guard asked != nil else { return }
                request.note = nil
                note = PrivateNoteTarget(file: nil)
            }
    }

    private var page: some View {
        LKPage(spacing: LK.Spacing.md) {
            if let project {
                header(project)
                Picker("Show", selection: $tab) {
                    ForEach(tabs, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                switch tab {
                case .chats: chatRows
                case .jobs:
                    PrivateJobsList(model: jobs, client: client, host: host, projectId: projectId,
                                    failure: jobsFailure, retry: { Task { await loadJobs() } },
                                    open: { shownJob = $0 }, failed: { toast = LKToast(text: $0) })
                case .files: fileRows
                }
            } else {
                LKLoading()
            }
        }
        .refreshable { await load() }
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
                    .disabled(host.agents.isEmpty)
            }
        }
        .lkToast($toast, above: 84)
        .task { await load() }
        .task(id: hasJobs) { await loadJobs() }
        .onChange(of: noJobs, initial: true) { _, noJobs in
            if noJobs && tab == .jobs { tab = .chats }
        }
        // Also on the way back to the page: what went wrong meanwhile is said, not lost.
        .onChange(of: uploads.failures(in: projectId), initial: true) { old, now in
            guard now > 0, now >= old, tab != .files else { return }
            toast = LKToast(text: now == 1 ? "A file wasn't added. See Files." : "\(now) files weren't added. See Files.")
        }
        .confirmationDialog("Delete \(project?.name ?? "this project")?", isPresented: $confirmingDelete,
                            titleVisibility: .visible) {
            Button("Delete Project", role: .destructive) { delete() }
        } message: {
            Text("Its private chats, files and jobs are erased for good.")
        }
        .confirmationDialog("Remove \(removing?.name ?? "this file") from this project?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { file in
            Button("Remove from Project", role: .destructive) { remove(file) }
        } message: { file in
            Text(file.isChatCopy ? "Only this copy goes. The original chat stays where it is."
                 : file.made_by != nil ? "It's erased for good, and leaves the chat it was made in."
                 : "The private copy is erased for good.")
        }
    }

    // MARK: - The top

    private func header(_ project: PrivateProject) -> some View {
        VStack(alignment: .leading, spacing: LK.Spacing.xs) {
            // Where the emoji is: private projects have none.
            Image(systemName: "lock.fill")
                .font(.system(size: 30))
                .foregroundStyle(LK.Palette.accent)
                .frame(minHeight: 52)
                .accessibilityLabel("Private project")
            Text(project.name)
                .font(LK.Typography.largeTitle)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if !project.goal.isEmpty {
                Text(project.goal).font(LK.Typography.callout).foregroundStyle(.secondary)
            }
            faces
        }
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var faces: some View {
        let agents = chats.reduce(into: [String]()) { if !$0.contains($1.profile_id) { $0.append($1.profile_id) } }
        if !agents.isEmpty {
            HStack(spacing: LK.Spacing.sm) {
                HStack(spacing: -10) {
                    ForEach(agents.prefix(5), id: \.self) { id in
                        LKAgentAvatar(id: id, palette: host.palette(id), size: 28)
                            .padding(2)
                            .background(LK.Canvas.page, in: Circle())
                    }
                }
                .accessibilityHidden(true)
                Text(agents.count == 1 ? host.name(agents[0]) : "\(agents.count) agents")
                    .font(LK.Typography.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.top, LK.Spacing.sm)
            .accessibilityElement(children: .combine)
        }
    }

    // MARK: - Chats

    @ViewBuilder
    private var chatRows: some View {
        if chats.isEmpty {
            LKEmpty("No Chats Yet", "Start one below. To bring in an earlier chat, tap Add on the Files tab.",
                    symbol: "bubble.left.and.bubble.right")
        } else {
            PrivateChatList(client: client, host: host, chats: chats,
                            open: { path.append(.chat($0)) }, failed: { toast = LKToast(text: $0) })
        }
    }

    // MARK: - Files

    @ViewBuilder
    private var fileRows: some View {
        let coming = uploads.rows(in: projectId)
        ProjectAddMenu(request: $request, addChat: { addingChat = true })
        ForEach(coming) { item in
            ProjectUploadRow(item: item, asksFirst: uploads.asksBeforeRemoving(item),
                             retry: uploads.canRetry(item) ? { uploads.retry(item) } : nil,
                             remove: { uploads.clear([item.id]) })
        }
        if let files {
            if files.isEmpty, coming.isEmpty {
                LKEmpty("No Files Yet", "Tap Add for a file, a photo, a new text file or a copy of an earlier chat. "
                        + "Google Drive, Dropbox and Box show under Choose Files once their apps are on your iPhone "
                        + "and switched on in Files. Files from the project's chats show here by themselves.",
                        symbol: "doc")
            }
            ForEach(files) { file in fileRow(file) }
        } else if let failure {
            LKEmpty.failed("Couldn't Load This Project", failure) { Task { await load() } }
        } else {
            LKLoading()
        }
    }

    private func fileRow(_ file: PrivateFile) -> some View {
        Button { open(file) } label: {
            PrivateFileRow(client: client, file: file, agent: file.made_by.map(host.name))
        }
        .buttonStyle(.lkPressable)
        .accessibilityHint(file.isEditableText ? "Opens it to edit" : "Opens it")
        .contextMenu {
            // As an ordinary project: a file sent in a chat is part of that chat.
            if !file.isFromChat {
                if file.isEditableText {
                    Button("Edit", systemImage: "square.and.pencil") { note = PrivateNoteTarget(file: file) }
                }
                Button("Remove from Project", systemImage: "minus.circle", role: .destructive) { removing = file }
            }
        }
    }

    private func open(_ file: PrivateFile) {
        // Your own words open ready to change; everything else opens to read.
        if file.isEditableText {
            note = PrivateNoteTarget(file: file)
        } else {
            opened = file
        }
    }

    // MARK: - Actions

    private func menu(_ project: PrivateProject) -> some View {
        Menu {
            Button("Rename and Goal", systemImage: "pencil") { editing = project }
            if hasJobs {
                Button("New Job", systemImage: "checklist") { makingJob = true }
                    .disabled(client.jobChats(in: projectId).isEmpty || !jobs.loaded)
            }
            Divider()
            Button("Delete Project…", systemImage: "trash", role: .destructive) { confirmingDelete = true }
        } label: {
            Label("More", systemImage: "ellipsis")
        }
        .menuOrder(.fixed)
    }

    private func load() async {
        failure = nil
        do {
            try await client.openProject(projectId)
        } catch {
            guard !Task.isCancelled else { return }
            if (error as? PrivateError)?.code == "UNKNOWN_PROJECT" { return path.removeAll() }
            failure = PrivateWords.reason(error)
            if files != nil { toast = LKToast(text: "Couldn't refresh: \(PrivateWords.reason(error))") }
        }
        await loadJobs()
    }

    private func loadJobs() async {
        guard hasJobs else { return }
        jobsFailure = nil
        do {
            try await jobs.load()
        } catch {
            guard !Task.isCancelled else { return }
            if jobs.loaded {
                if tab == .jobs { toast = LKToast(text: "Couldn't refresh: \(PrivateWords.reason(error))") }
            } else {
                jobsFailure = PrivateWords.reason(error)
            }
        }
    }

    private func newChat() {
        if host.agents.count == 1, let only = host.agents.first {
            start(only.id)
        } else {
            pickingAgent = true
        }
    }

    private func start(_ agent: String) {
        path.append(.chat(client.newChat(in: projectId, with: agent)))
    }

    private func delete() {
        Task {
            do { try await client.deleteProject(projectId) }  // `gone` leaves the page
            catch { toast = LKToast(text: PrivateWords.reason(error)) }
        }
    }

    private func remove(_ file: PrivateFile) {
        Task {
            do { try await client.removeFile(file.file_id, from: projectId) }
            catch { toast = LKToast(text: PrivateWords.reason(error)) }
        }
    }
}

extension PrivateFile {
    /// When it was added, or last written over.
    var changed: Date? { PrivateDate.parse(updated_at ?? created_at) }
}

/// A file's row, as in an ordinary project: its picture or symbol, its name, what it is and whose.
struct PrivateFileRow: View {
    @ObservedObject var client: PrivateClient
    let file: PrivateFile
    /// The agent that made it; nil: it's the user's.
    let agent: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    /// Only for the ordinary row's words and symbol; it's never handed to the ordinary viewer or picture maker,
    /// which keep copies.
    private var shown: FileToView { FileToView(id: file.file_id, name: file.name, mime: file.mime, size: file.size) }

    /// In an ordinary project's words: "Added by you", or "You" for one sent in a chat.
    private var who: String { file.isChatCopy ? "Copy of a chat" : agent ?? (file.isFromChat ? "You" : "Added by you") }

    var body: some View {
        let when = file.changed.map { LKTime.listLabel($0) }
        LKFileRowLayout(spacing: LK.Spacing.md) {
            PrivateFilePicture(client: client, file: file, shown: shown)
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
        .accessibilityLabel([shown.spoken(), agent.map { "from \($0)" }
                             ?? (file.isChatCopy ? "copy of a chat" : file.isFromChat ? "from you" : "added by you"),
                             when].compactMap { $0 }.joined(separator: ", "))
    }
}

/// The square before a file's name, as `FilePicture`; a photo's picture is made in memory and never kept on the
/// phone.
private struct PrivateFilePicture: View {
    let client: PrivateClient
    let file: PrivateFile
    let shown: FileToView
    @State private var picture: CGImage?

    private var isPhoto: Bool { FilePicture.kind(of: shown) == .photo }

    var body: some View {
        RoundedRectangle(cornerRadius: LK.Radius.small, style: .continuous)
            .fill(LK.Palette.accent.opacity(0.14))
            .overlay {
                if let picture {
                    Image(decorative: picture, scale: 1).resizable().scaledToFill()
                } else {
                    Image(systemName: file.isChatCopy ? "text.bubble" : LKFileText.symbol(name: file.name, mime: file.mime))
                        .font(.system(size: 40 * 0.43, weight: .medium))
                        .foregroundStyle(LK.Palette.accent)
                }
            }
            .frame(width: 40, height: 40)
            .clipShape(RoundedRectangle(cornerRadius: LK.Radius.small, style: .continuous))
            .accessibilityHidden(true)
            .task(id: file) {
                // Scrolling past doesn't fetch anything.
                guard isPhoto, (try? await Task.sleep(nanoseconds: 250_000_000)) != nil,
                      let data = try? await client.data(for: file) else { return }
                picture = await Task.detached(priority: .utility) { Self.small(data) }.value
            }
    }

    private nonisolated static func small(_ data: Data) -> CGImage? {
        let keep = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, keep) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 300,
        ] as CFDictionary)
    }
}

/// Which agent a new private chat is with.
struct PrivateAgentPicker: View {
    let agents: [PrivateHost.Agent]
    let pick: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var rowsHeight: CGFloat = 0

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(agents) { agent in
                        Button { pick(agent.id) } label: {
                            LKAgentPickRow(.init(id: agent.id, palette: agent.palette, name: agent.name,
                                                 detail: agent.detail))
                        }
                        .buttonStyle(.lkPressable)
                        .accessibilityHint("Starts a new private chat")
                    }
                }
                .padding(.horizontal, LK.Spacing.lg)
                .padding(.vertical, LK.Spacing.sm)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowsHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .navigationTitle("New Chat")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .presentationDetents(rowsHeight > 0 ? [.height(rowsHeight + 72)] : [.medium])
        .presentationDragIndicator(.visible)
    }
}
