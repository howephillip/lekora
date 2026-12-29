import SwiftUI
import UniformTypeIdentifiers

// "From Project" in the + menu by the message box (docs/projects.md): the project's files and documents, to send
// with a message.

/// One tap on "From Project": what's picked goes to that chat, whatever is shown by the time it's ready.
struct ProjectFilesRequest: Identifiable, Equatable {
    let chat: String
    let projectId: String
    /// How many more the message takes.
    let room: Int
    var id: String { chat + "/" + projectId }
}

/// The chat's side of "From Project": whether the + menu offers it, and its sheet.
struct FromProject: ViewModifier {
    @ObservedObject var gateway: GatewayClient
    /// The project the current chat is in; nil in a group or outside a project.
    let projectId: String?
    /// The projects the menu offers it for: their plugin can (one from before added files doesn't say so).
    @Binding var offered: Set<String>
    @Binding var request: ProjectFilesRequest?
    let attach: @MainActor (LKPendingAttachment, String) -> Void

    func body(content: Content) -> some View {
        content
            .task(id: "\(projectId ?? "")|\(gateway.isOnline)") {
                guard let projectId, gateway.isOnline, !offered.contains(projectId) else { return }
                // Asked again until it answers: a slow connection mustn't hide the menu item.
                while !Task.isCancelled {
                    do {
                        if try await gateway.projectDetail(projectId).can_add_files == true { offered.insert(projectId) }
                        return
                    } catch let error as HostError where error.code != "TIMEOUT" && error.code != "DISCONNECTED" {
                        return  // it answered: no such project
                    } catch {
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                    }
                }
            }
            .sheet(item: $request) { asked in
                ProjectFilePicker(gateway: gateway, projectId: asked.projectId, limit: asked.room) { items in
                    for item in items { attach(item, asked.chat) }
                }
            }
    }
}

/// A project's files and documents: tick some, and they become attachments.
struct ProjectFilePicker: View {
    @ObservedObject var gateway: GatewayClient
    let projectId: String
    let limit: Int
    let onPick: ([LKPendingAttachment]) -> Void

    private enum Item {
        case file(ProjectFile)
        case document(ProjectDocument)

        var key: String {
            switch self {
            case .file(let file): return "file/" + file.file_id
            case .document(let document): return "document/" + document.id
            }
        }

        var name: String {
            switch self {
            case .file(let file): return file.name
            case .document(let document): return document.title
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var detail: ProjectDetail?
    @State private var failure: String?
    /// Item keys, in the order ticked (the order they're attached in).
    @State private var picked: [String] = []
    @State private var fetching: Task<Void, Never>?
    @State private var problem: String?

    init(gateway: GatewayClient, projectId: String, limit: Int,
         onPick: @escaping ([LKPendingAttachment]) -> Void) {
        self.gateway = gateway
        self.projectId = projectId
        self.limit = limit
        self.onPick = onPick
    }

    private var files: [ProjectFile] { detail?.files ?? [] }
    private var documents: [ProjectDocument] { detail?.documents ?? [] }
    private var isEmpty: Bool { files.isEmpty && documents.isEmpty }
    private var items: [Item] { documents.map(Item.document) + files.map(Item.file) }

    private var chosen: [Item] {
        let all = items
        return picked.compactMap { key in all.first { $0.key == key } }
    }

    var body: some View {
        NavigationStack {
            list
                .lkBottomBar {
                    if !isEmpty {
                        LKPrimaryButton(buttonTitle) { fetch() }
                            .disabled(chosen.isEmpty || fetching != nil)
                    }
                }
                .navigationTitle("From Project")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") {
                            fetching?.cancel()
                            dismiss()
                        }
                    }
                }
                // Again when the connection is back, and when the instance says something changed.
                .task(id: "\(gateway.isOnline)|\(gateway.projectChanges)") { await load() }
        }
        .interactiveDismissDisabled(fetching != nil)  // Cancel says it: a stray swipe doesn't lose the picks
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var list: some View {
        LKPage(spacing: LK.Spacing.sm) {
            if let problem { LKNotice(.warning, problem) }
            if detail != nil {
                if isEmpty {
                    LKEmpty("No Files Yet", "Add some on the project's Files tab.", symbol: "doc")
                } else {
                    // Headed only when there are both.
                    if !documents.isEmpty && !files.isEmpty { LKSectionTitle("Documents") }
                    ForEach(documents) { document in documentRow(document) }
                    if !documents.isEmpty && !files.isEmpty { LKSectionTitle("Files") }
                    ForEach(files) { file in fileRow(file) }
                    if picked.count >= limit {
                        LKSectionNote("Up to \(GatewayClient.maxFilesPerMessage) photos or files per message.")
                    }
                }
            } else if !gateway.isOnline {
                LKEmpty.notConnected("This project's files are", gateway.savedHost?.instanceName)
            } else if let failure {
                LKEmpty.failed("Couldn't Load the Files", failure) { Task { await load() } }
            } else {
                LKLoading()
            }
        }
    }

    private var buttonTitle: String {
        if fetching != nil { return "Getting the Files…" }
        switch chosen.count {
        case 0: return "Attach"
        case 1: return "Attach 1 File"
        default: return "Attach \(chosen.count) Files"
        }
    }

    // MARK: - Rows

    private func fileRow(_ file: ProjectFile) -> some View {
        let key = Item.file(file).key
        let shown = FileToView(file.file)
        let who = file.isAdded ? "You" : file.profile_id.map(gateway.agentName)
        let when = file.at.map { LKTime.listLabel(Date(timeIntervalSince1970: $0)) }
        let words = [shown.words(by: who), when].compactMap { $0 }.joined(separator: " · ")
        let spoken = [shown.spoken(by: who), when].compactMap { $0 }.joined(separator: ", ")
        return row(key, name: file.name, words: words, spoken: spoken) {
            FilePicture(file: shown, instance: gateway.savedHost?.instanceId, side: 40, tint: LK.Palette.accent,
                        busy: picked.contains(key) && fetching != nil, ready: gateway.isOnline) { _ in
                await gateway.pictureFile(file.file)
            }
        }
    }

    private func documentRow(_ document: ProjectDocument) -> some View {
        let key = Item.document(document).key
        let kind = ArtifactRendering.kindName(document.kind, language: document.language)
        let who = gateway.agentName(document.profile_id)
        return row(key, name: document.title, words: "\(kind) · \(who)",
                   spoken: "\(document.title), \(kind), from \(who)") {
            RoundedRectangle(cornerRadius: LK.Radius.small, style: .continuous)
                .fill(LK.Palette.accent.opacity(0.14))
                .frame(width: 40, height: 40)
                .overlay {
                    if picked.contains(key) && fetching != nil {
                        ProgressView().tint(LK.Palette.accent)
                    } else {
                        Image(systemName: ArtifactRendering.symbol(document.kind))
                            .font(.system(size: 18, weight: .medium))  // the tile doesn't grow with the text
                            .foregroundStyle(LK.Palette.accent)
                    }
                }
                .accessibilityHidden(true)
        }
    }

    private func row<Picture: View>(_ key: String, name: String, words: String, spoken: String,
                                    @ViewBuilder picture: () -> Picture) -> some View {
        let ticked = picked.contains(key)
        let square = picture()
        let large = typeSize.isAccessibilitySize
        let tick = Image(systemName: ticked ? "checkmark.circle.fill" : "circle")
            .font(.title3)
            .foregroundStyle(ticked ? AnyShapeStyle(LK.Palette.accent)
                             : large ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
            .accessibilityHidden(true)
        let text = VStack(alignment: .leading, spacing: 2) {
            Text(name).font(LK.Typography.subheadline.weight(.semibold)).lineLimit(large ? nil : 2).truncationMode(.middle)
            Text(words).font(LK.Typography.caption).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        return Button { toggle(key) } label: {
            LKFileRowLayout(spacing: LK.Spacing.md) {
                if large {
                    // The tick beside the icon, so it's seen without scrolling past the name.
                    HStack { square; Spacer(); tick }
                    text
                } else {
                    square
                    text
                    tick
                }
            }
            .lkSoftCard(padding: 12)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spoken)
        }
        .buttonStyle(.lkPressable)
        .disabled(fetching != nil || (!ticked && picked.count >= limit))
        .accessibilityAddTraits(ticked ? .isSelected : [])
    }

    private func toggle(_ key: String) {
        if let index = picked.firstIndex(of: key) {
            picked.remove(at: index)
        } else if picked.count < limit {
            picked.append(key)
        }
    }

    // MARK: - Fetching

    private func reason(_ error: Error) -> String {
        (error as? HostError)?.reason ?? error.localizedDescription
    }

    private func load() async {
        guard gateway.isOnline else { return }
        failure = nil
        do {
            let fresh = try await gateway.projectDetail(projectId)
            guard !Task.isCancelled else { return }
            detail = fresh
            let there = Set(items.map(\.key))
            picked.removeAll { !there.contains($0) }
        } catch {
            guard !Task.isCancelled, !(error is CancellationError), detail == nil else { return }
            failure = reason(error)
        }
    }

    /// Fetches the ticked ones to the phone, then hands them over, all or none.
    private func fetch() {
        let wanted = chosen
        problem = nil
        fetching = Task {
            defer { fetching = nil }
            var ready: [LKPendingAttachment] = []
            for item in wanted {
                do {
                    switch item {
                    case .file(let file): ready.append(try await gateway.projectAttachment(for: file))
                    case .document(let document): ready.append(try await attachment(for: document))
                    }
                } catch {
                    if !Task.isCancelled { problem = "Couldn't get \(item.name): \(reason(error))" }
                    return
                }
                if Task.isCancelled { return }
            }
            onPick(ready)
            dismiss()
        }
    }

    /// A document's latest version as a file of its own: an ordinary new attachment.
    private func attachment(for document: ProjectDocument) async throws -> LKPendingAttachment {
        let latest = try await gateway.artifact(document.artifact_id, in: document.profile_id)
        let name = ArtifactRendering.fileName(title: latest.title, kind: latest.kind, language: latest.language)
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Attachments/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        let data = Data(latest.content.utf8)
        try data.write(to: url)
        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "text/plain"
        var item = LKPendingAttachment(url: url, name: name, mime: mime, size: data.count)
        item.copyOf = document.artifact_id
        return item
    }
}
