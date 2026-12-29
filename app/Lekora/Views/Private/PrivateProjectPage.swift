import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

// One private project: its goal, its chats and its files, laid out like an ordinary project's page. There is no
// "Stop Being Private": a project is private because it was made that way.

struct PrivateProjectPage: View {
    private enum Tab: String, CaseIterable {
        case chats = "Chats"
        case files = "Files"
    }

    @ObservedObject var client: PrivateClient
    let host: PrivateHost
    let projectId: String
    @Binding var path: [PrivateRoute]

    @State private var tab = Tab.chats
    @State private var failure: String?
    @State private var toast: LKToast?
    @State private var editing: PrivateProject?
    @State private var confirmingDelete = false
    @State private var pickingAgent = false
    @State private var addingChat = false
    @State private var choosingFiles = false
    @State private var choosingPhotos = false
    @State private var photos: [PhotosPickerItem] = []
    /// What's going up: its name and how far.
    @State private var adding: (name: String, done: Double)?
    @State private var opened: PrivateFile?
    @State private var removing: PrivateFile?

    private var project: PrivateProject? { client.project(projectId) }
    private var chats: [PrivateChat] { client.chats(in: projectId) }
    private var files: [PrivateFile]? { client.projectFiles[projectId] }
    private var gone: Bool { client.loaded && project == nil }

    var body: some View {
        LKPage(spacing: LK.Spacing.md) {
            if let project {
                header(project)
                PrivateJobsRow(model: client.jobs, client: client, host: host, projectId: projectId)
                Picker("Show", selection: $tab) {
                    ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                switch tab {
                case .chats: chatRows
                case .files: fileRows
                }
            } else {
                LKLoading()
            }
        }
        .refreshable { await load() }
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
        .onChange(of: gone, initial: true) { _, gone in
            // Deleted, here or on another phone.
            if gone { path.removeAll() }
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
        .sheet(item: $opened) { PrivateFileViewer(client: client, file: $0) }
        .photosPicker(isPresented: $choosingPhotos, selection: $photos, maxSelectionCount: 10, matching: .images)
        .onChange(of: photos) { _, items in
            guard !items.isEmpty else { return }
            photos = []
            Task { await addPhotos(items) }
        }
        .fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            Task { await addFiles(urls) }
        }
        .confirmationDialog("Delete \(project?.name ?? "this project")?", isPresented: $confirmingDelete,
                            titleVisibility: .visible) {
            Button("Delete Project", role: .destructive) { delete() }
        } message: {
            Text("Its private chats and files are erased for good.")
        }
        .confirmationDialog("Remove this from the project?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { file in
            Button("Remove", role: .destructive) { remove(file) }
        } message: { file in
            Text(file.isChatCopy ? "Only this copy goes. The original chat stays where it is."
                 : "The private copy is erased for good.")
        }
    }

    // MARK: - The top

    private func header(_ project: PrivateProject) -> some View {
        VStack(alignment: .leading, spacing: LK.Spacing.xs) {
            Image(systemName: "lock.fill")
                .font(.system(size: 30))
                .foregroundStyle(LK.Palette.accent)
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

    // MARK: - Chats and files

    @ViewBuilder
    private var chatRows: some View {
        if chats.isEmpty {
            LKEmpty("No Chats Yet", "Start one below.", symbol: "bubble.left.and.bubble.right")
        } else {
            PrivateChatList(client: client, host: host, chats: chats,
                            open: { path.append(.chat($0)) }, failed: { toast = LKToast(text: $0) })
        }
    }

    @ViewBuilder
    private var fileRows: some View {
        addMenu
        if let adding {
            HStack(spacing: LK.Spacing.md) {
                ProgressView()
                Text("Adding \(adding.name)… \(Int(adding.done * 100))%")
                    .font(LK.Typography.subheadline).monospacedDigit().lineLimit(2)
            }
            .lkSoftCard()
        }
        if let files {
            if files.isEmpty, adding == nil {
                LKEmpty("No Files Yet", "Add a file, a photo, or a copy of an earlier chat.", symbol: "doc")
            }
            ForEach(files) { file in
                Button { opened = file } label: { PrivateFileRow(file: file) }
                    .buttonStyle(.lkPressable)
                    .contextMenu {
                        Button("Remove from Project", systemImage: "minus.circle", role: .destructive) { removing = file }
                    }
            }
        } else if let failure {
            LKEmpty.failed("Couldn’t Load the Files", failure) { Task { await load() } }
        } else {
            LKLoading()
        }
    }

    private var addMenu: some View {
        Menu {
            Button("A Chat", systemImage: "text.bubble") { addingChat = true }
            Button("Choose Files", systemImage: "folder") { choosingFiles = true }
            Button("Photo Library", systemImage: "photo.on.rectangle") { choosingPhotos = true }
        } label: {
            HStack(spacing: LK.Spacing.sm) {
                Image(systemName: "plus").accessibilityHidden(true)
                Text("Add")
            }
            .font(LK.Typography.body.weight(.semibold))
            .foregroundStyle(LK.Palette.accent)
            .frame(maxWidth: .infinity, minHeight: 24)
            .lkSoftCard()
        }
        .menuOrder(.fixed)
        .buttonStyle(.lkPressable)
        .disabled(adding != nil)
        .accessibilityLabel("Add a chat or a file")
    }

    // MARK: - Actions

    private func menu(_ project: PrivateProject) -> some View {
        Menu {
            Button("Rename and Goal", systemImage: "pencil") { editing = project }
            Button("Add Chat as Context…", systemImage: "text.bubble") { addingChat = true }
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
            if files != nil { toast = LKToast(text: "Couldn’t refresh: \(PrivateWords.reason(error))") }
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

    private func addPhotos(_ items: [PhotosPickerItem]) async {
        for (index, item) in items.enumerated() {
            do {
                let picked = try await PrivatePicked.photo(item, index: index)
                try await add(picked)
            } catch {
                toast = LKToast(text: PrivatePicked.words(error))
            }
        }
    }

    private func addFiles(_ urls: [URL]) async {
        for url in urls {
            do {
                try await add(try PrivatePicked.file(url))
            } catch {
                toast = LKToast(text: PrivatePicked.words(error))
            }
        }
    }

    private func add(_ picked: PrivatePicked) async throws {
        adding = (picked.name, 0)
        defer { adding = nil }
        try await client.upload(picked.data, name: picked.name, mime: picked.mime, toProject: projectId) {
            adding = (picked.name, $0)
        }
    }
}

struct PrivateFileRow: View {
    let file: PrivateFile

    var body: some View {
        HStack(spacing: LK.Spacing.md) {
            Image(systemName: file.isChatCopy ? "text.bubble" : file.isImage ? "photo" : "doc")
                .foregroundStyle(LK.Palette.accent)
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                .frame(width: 40, height: 40)
                .background(LK.Palette.accent.opacity(0.14),
                            in: RoundedRectangle(cornerRadius: LK.Radius.small, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name).font(LK.Typography.subheadline.weight(.semibold)).lineLimit(2).truncationMode(.middle)
                Text(words).font(LK.Typography.caption).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
        }
        .lkSoftCard(padding: 12)
        .accessibilityElement(children: .combine)
    }

    private var words: String {
        let what = file.isChatCopy ? "Copy of a chat, to read"
            : ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file)
        let when = PrivateDate.parse(file.created_at).map { LKTime.listLabel($0) }
        return [what, when].compactMap { $0 }.joined(separator: " · ")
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
                            LKAgentPickRow(.init(id: agent.id, palette: agent.palette, name: agent.name))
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
        // Solid: the page's own button, right behind a short sheet, shows through glass as a smear.
        .presentationBackground(LK.Canvas.page)
        .presentationDragIndicator(.visible)
    }
}
