import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

// Adding your own files to a project (docs/projects.md, "Adding your own files").

/// Files on their way into a project. Kept apart from the page, so leaving it loses neither the upload nor what
/// went wrong: both are there when you're back. On disk too (`ProjectPending`), so what iOS closing the app cut
/// short is there to try again.
@MainActor
final class ProjectUploads: ObservableObject {
    static let shared = ProjectUploads()
    /// How often a file starts again by itself after the connection was lost under it.
    static let mostRetries = 3

    enum Source {
        /// Picked in Files (Google Drive, Dropbox, Box and iCloud Drive come this way too).
        case file(URL)
        case photo(PhotosPickerItem, index: Int)
        /// Already copied: a picture just taken.
        case copied(LKPendingAttachment)
    }

    struct Item: Identifiable, Equatable {
        enum Stage: Equatable {
            case waiting
            case preparing
            case sending(Double)
            /// Done; the row stays until the page has the file.
            case added(fileId: String)
            case failed(String)
        }

        var id = UUID()
        let project: ProjectKey
        var name: String
        var stage = Stage.waiting
        /// The app's copy is the only one there is (a picture just taken).
        var onlyCopy = false
        /// The file on the computer, once it has arrived there.
        var uploaded: String?
    }

    @Published private(set) var items: [Item] = []
    private var sources: [UUID: Source] = [:]
    private var copies: [UUID: LKPendingAttachment] = [:]
    /// Picked files the app holds access to until its own copy is made (or the row goes).
    private var held: [UUID: URL] = [:]
    /// One at a time per project, in the order they were chosen.
    private var queues: [ProjectKey: Task<Void, Never>] = [:]
    /// The copy being made, so Cancel can stop waiting for it.
    private var preparations: [UUID: Preparation] = [:]
    private let kept: ProjectPending
    /// Before starting again: a connection that's gone is noticed meanwhile.
    var retryPause: TimeInterval = 1

    init(kept: ProjectPending = .standard) {
        self.kept = kept
        restore()
    }

    /// What was still on its way when the app closed: failed rows, to try again or dismiss.
    private func restore() {
        for saved in kept.uploads() {
            var item = Item(id: saved.id, project: ProjectKey(instanceId: saved.instanceId, projectId: saved.projectId),
                            name: saved.name, onlyCopy: saved.onlyCopy, uploaded: saved.uploaded)
            if let url = kept.copy(of: saved) {
                let copy = LKPendingAttachment(url: url, name: saved.name, mime: saved.mime ?? "application/octet-stream",
                                               size: saved.size ?? 0)
                sources[item.id] = .copied(copy)
                copies[item.id] = copy
                item.stage = .failed(saved.failure ?? "Lekora was closed before it finished.")
            } else {
                item.stage = .failed(saved.failure ?? "Lekora was closed before it was added. Add it again.")
            }
            items.append(item)
        }
    }

    /// Writes down what of a project isn't in it yet.
    private func keep(_ project: ProjectKey) {
        let waiting = items.compactMap { item -> ProjectPending.Upload? in
            guard item.project == project else { return nil }
            var failure: String?
            switch item.stage {
            case .added: return nil
            case .failed(let reason): failure = reason
            default: break
            }
            let copy = copies[item.id]
            return ProjectPending.Upload(id: item.id, instanceId: project.instanceId, projectId: project.projectId,
                                         name: item.name, onlyCopy: item.onlyCopy, uploaded: item.uploaded,
                                         failure: failure, file: copy?.url.lastPathComponent, mime: copy?.mime,
                                         size: copy?.size)
        }
        kept.keep(waiting, instanceId: project.instanceId, projectId: project.projectId)
    }

    /// The rows to show: all but the finished ones the page already lists.
    func rows(in project: ProjectKey, listed: [ProjectFile]) -> [Item] {
        items.filter { item in
            guard item.project == project else { return false }
            if case .added(let fileId) = item.stage { return !listed.contains { $0.file_id == fileId } }
            return true
        }
    }

    func finished(in project: ProjectKey) -> Set<UUID> {
        Set(items.filter { item in
            if case .added = item.stage { return item.project == project }
            return false
        }.map(\.id))
    }

    /// Rows that say they failed although the project lists their file (the answer was lost).
    func landed(in project: ProjectKey, listed: [ProjectFile]) -> Set<UUID> {
        Set(items.filter { item in
            guard item.project == project, case .failed = item.stage, let file = item.uploaded else { return false }
            return listed.contains { $0.file_id == file && $0.isAdded }
        }.map(\.id))
    }

    func failures(in project: ProjectKey) -> Int {
        items.filter { item in
            if case .failed = item.stage { return item.project == project }
            return false
        }.count
    }

    func canRetry(_ item: Item) -> Bool { sources[item.id] != nil }

    /// Taking the row away would delete the only copy.
    func asksBeforeRemoving(_ item: Item) -> Bool { item.onlyCopy && copies[item.id] != nil }

    func add(_ chosen: [Source], to project: ProjectKey, through gateway: GatewayClient) {
        for source in chosen {
            var item = Item(project: project, name: Self.name(of: source))
            if case .copied(let made) = source {
                // The only copy: somewhere iOS won't empty, straight away.
                let copy = kept.adopt(made, row: item.id, instanceId: project.instanceId, projectId: project.projectId)
                item.onlyCopy = true
                sources[item.id] = .copied(copy)
                copies[item.id] = copy
            } else {
                sources[item.id] = source
            }
            items.append(item)
            // Taken now, not when its turn comes: the picker's permission is for right after picking.
            if case .file(let url) = source, url.startAccessingSecurityScopedResource() { held[item.id] = url }
            enqueue(item.id, in: project, through: gateway)
        }
        keep(project)
    }

    /// Something that never got as far as uploading.
    func fail(_ name: String, _ reason: String, in project: ProjectKey) {
        items.append(Item(project: project, name: name, stage: .failed(reason)))
        LKSpoken.now("Couldn't add \(name). \(reason)")
    }

    func retry(_ item: Item, through gateway: GatewayClient) {
        guard sources[item.id] != nil, let now = items.first(where: { $0.id == item.id }),
              case .failed = now.stage else { return }
        update(item.id) { $0.stage = .waiting }
        keep(item.project)
        enqueue(item.id, in: item.project, through: gateway)
    }

    /// Takes rows away: cancelled, dismissed, or the page shows the file now.
    func clear(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let projects = Set(items.filter { ids.contains($0.id) }.map(\.project))
        for id in ids { release(id) }
        items.removeAll { ids.contains($0.id) }
        for project in projects { keep(project) }
    }

    /// The project is gone: so are its rows and copies. What's still waiting isn't sent.
    func forget(_ project: ProjectKey) {
        clear(Set(items.filter { $0.project == project }.map(\.id)))
    }

    /// The phone forgot this computer: nothing for it stays here.
    func forget(instanceId: String) {
        clear(Set(items.filter { $0.project.instanceId == instanceId }.map(\.id)))
        kept.forget(instanceId: instanceId)
    }

    /// Lets go of what a row holds: it won't be sent (again).
    private func release(_ id: UUID) {
        stopPreparing(id)
        discardCopy(id)
        sources[id] = nil
        letGo(id)
    }

    private func letGo(_ id: UUID) {
        held.removeValue(forKey: id)?.stopAccessingSecurityScopedResource()
    }

    private func enqueue(_ id: UUID, in project: ProjectKey, through gateway: GatewayClient) {
        let before = queues[project]
        queues[project] = Task { [weak self] in
            await before?.value
            await self?.send(id, through: gateway)
        }
    }

    private func has(_ id: UUID) -> Bool { items.contains { $0.id == id } }

    /// Still the pairing it was chosen for.
    private func isStill(_ project: ProjectKey, on gateway: GatewayClient) -> Bool {
        !gateway.isRetired && gateway.savedHost?.instanceId == project.instanceId
    }

    /// One file. A failure stays on its row and the next one goes on. Without a connection, or when it's lost
    /// part way, the row waits and starts again by itself.
    private func send(_ id: UUID, through gateway: GatewayClient) async {
        guard let item = items.first(where: { $0.id == id }), let source = sources[id] else { return }
        let project = item.project
        var name = item.name
        var cuts = 0
        // Time to go on for a while when you leave the app.
        let time = UploadTime()
        time.begin()
        defer { time.end() }
        while true {
            do {
                if copies[id] == nil {
                    update(id) { $0.stage = .preparing }
                    let made = try await prepare(source, for: id)
                    guard has(id) else {
                        Self.discard(made)
                        return release(id)
                    }
                    copies[id] = kept.adopt(made, row: id, instanceId: project.instanceId, projectId: project.projectId)
                    letGo(id)
                }
                // The row went while the file was being fetched (cancelled, or its project was deleted).
                guard has(id), let copy = copies[id] else { return release(id) }
                name = copy.name
                update(id) { $0.name = copy.name }
                keep(project)
                if !gateway.isOnline {
                    update(id) { $0.stage = .waiting }
                    time.end()
                    while has(id), !gateway.isOnline, isStill(project, on: gateway) {
                        try? await Task.sleep(nanoseconds: 300_000_000)
                    }
                    time.begin()
                    guard has(id) else { return release(id) }
                }
                // Never to another computer than the one it was chosen for (the phone was paired again meanwhile).
                guard isStill(project, on: gateway) else {
                    let same = gateway.savedHost?.instanceId == project.instanceId
                    throw HostError(code: "OTHER_INSTANCE", reason: same ? "This iPhone was paired again."
                                    : "This iPhone is paired with another computer now.")
                }
                update(id) { $0.stage = .sending(0) }
                let added = try await gateway.addProjectFile(
                    at: copy.url, name: copy.name, mime: copy.mime, to: project.projectId, replacing: nil,
                    progress: { [weak self] value in
                        self?.update(id) { if case .sending = $0.stage { $0.stage = .sending(value) } }
                    },
                    wanted: { [weak self] in self?.has(id) == true },
                    uploaded: { [weak self] fileId in
                        self?.update(id) { $0.uploaded = fileId }
                        self?.keep(project)
                    })
                let there = has(id)
                update(id) { $0.stage = .added(fileId: added.file_id) }
                release(id)
                keep(project)
                if there { LKSpoken.now("Added \(name)") }
                return
            } catch {
                guard has(id) else { return release(id) }
                var tooLarge = false
                if case AttachmentImport.Problem.tooLarge = error { tooLarge = true }
                let code = (error as? HostError)?.code
                // A cloud file can't be fetched without a connection either.
                let lost = code == "DISCONNECTED" || code == "TIMEOUT"
                    || (copies[id] == nil && !gateway.isOnline && !tooLarge)
                if lost, cuts < Self.mostRetries {
                    cuts += 1
                    update(id) { $0.stage = .waiting }
                    try? await Task.sleep(nanoseconds: UInt64(retryPause * 1_000_000_000))
                    while has(id), !gateway.isOnline, isStill(project, on: gateway) {
                        time.end()
                        try? await Task.sleep(nanoseconds: 300_000_000)
                    }
                    time.begin()
                    guard has(id) else { return release(id) }
                    continue
                }
                // Trying again can't make it smaller: no Try Again.
                if tooLarge { release(id) }
                let reason = (error as? HostError)?.reason ?? error.localizedDescription
                update(id) { $0.stage = .failed(reason) }
                keep(project)
                LKSpoken.now("Couldn't add \(name). \(reason)")
                return
            }
        }
    }

    // MARK: Making the copy

    /// Waits for the copy, or until the row is cancelled: a cloud file that never arrives mustn't hold the
    /// ones behind it.
    private func prepare(_ source: Source, for id: UUID) async throws -> LKPendingAttachment {
        let coordination = Coordination()
        return try await withCheckedThrowingContinuation { done in
            let task = Task { [weak self] in
                let result: Result<LKPendingAttachment, Error>
                do {
                    result = .success(try await Self.copy(of: source, coordination))
                } catch {
                    result = .failure(error)
                }
                self?.prepared(id, result)
            }
            preparations[id] = Preparation(done: done, task: task, coordination: coordination)
        }
    }

    private func prepared(_ id: UUID, _ result: Result<LKPendingAttachment, Error>) {
        if let preparation = preparations.removeValue(forKey: id) {
            preparation.done.resume(with: result)
        } else if case .success(let late) = result {
            Self.discard(late)  // cancelled while it was still coming
        }
    }

    private func stopPreparing(_ id: UUID) {
        guard let preparation = preparations.removeValue(forKey: id) else { return }
        preparation.task.cancel()
        preparation.coordination.coordinator.cancel()
        preparation.done.resume(throwing: CancellationError())
    }

    private struct Preparation {
        let done: CheckedContinuation<LKPendingAttachment, Error>
        let task: Task<Void, Never>
        let coordination: Coordination
    }

    private func update(_ id: UUID, _ change: (inout Item) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[index])
    }

    private func discardCopy(_ id: UUID) {
        var copy = copies.removeValue(forKey: id)
        if copy == nil, case .copied(let made)? = sources[id] { copy = made }
        if let copy { Self.discard(copy) }
    }

    /// Each copy has a folder of its own.
    private static func discard(_ copy: LKPendingAttachment) {
        try? FileManager.default.removeItem(at: copy.url.deletingLastPathComponent())
    }

    private static func name(of source: Source) -> String {
        switch source {
        case .file(let url): return url.lastPathComponent
        case .photo(let item, let index):
            let kind = item.supportedContentTypes.first?.conforms(to: .movie) == true ? "Video" : "Photo"
            return index > 0 ? "\(kind) \(index + 1)" : kind
        case .copied(let made): return made.name
        }
    }

    private static func copy(of source: Source, _ coordination: Coordination) async throws -> LKPendingAttachment {
        switch source {
        case .file(let url): return try await ProjectFileCopy.make(url, coordination)
        case .photo(let item, let index):
            // A video is taken as a file: read into memory, a long one could end the app.
            if item.supportedContentTypes.first?.conforms(to: .movie) == true {
                return try await ProjectVideo.copy(of: item, index: index)
            }
            return try await AttachmentImport.fromPhotos(item, index: index)
        case .copied(let made): return made
        }
    }
}

/// One file coordinator, kept so another thread can `cancel()` its wait (which it's made for).
private final class Coordination: @unchecked Sendable {
    let coordinator = NSFileCoordinator()
}

/// Asks iOS to keep the app going while a file is on its way.
@MainActor
private final class UploadTime {
    #if canImport(UIKit)
    private var task = UIBackgroundTaskIdentifier.invalid

    func begin() {
        guard task == .invalid else { return }
        task = UIApplication.shared.beginBackgroundTask(withName: "Adding a file to a project") { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }
    #else
    func begin() {}
    func end() {}
    #endif
}

/// A picked file, copied into the app's temporary folder so it can be uploaded in pieces.
private enum ProjectFileCopy {
    static func make(_ source: URL, _ coordination: Coordination) async throws -> LKPendingAttachment {
        // Off the main thread, and off Swift's own threads: a file from Drive or Dropbox may have to be
        // downloaded first, and waiting for that blocks.
        let (url, size) = try await withCheckedThrowingContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                done.resume(with: Result { try ProjectFileCopy.coordinatedCopy(source, coordination) })
            }
        }
        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        return LKPendingAttachment(url: url, name: url.lastPathComponent, mime: mime, size: size)
    }

    /// Read through the file coordinator, which fetches a file that's only in the cloud.
    private static func coordinatedCopy(_ source: URL, _ coordination: Coordination) throws -> (URL, Int) {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let about = try? source.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
        // The picker only hands over a folder that looks like one file (a Pages or Keynote document): it goes zipped.
        let isPackage = about?.isDirectory == true
        let name = source.lastPathComponent + (isPackage ? ".zip" : "")
        // Known to be too big: said before it's downloaded.
        if !isPackage, let size = about?.fileSize, size > GatewayClient.maxFileBytes {
            throw AttachmentImport.Problem.tooLarge(name)
        }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Attachments/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent(name)
        var size = 0
        var problem: Error?
        var refused: NSError?
        coordination.coordinator.coordinate(readingItemAt: source, options: isPackage ? [.forUploading] : [],
                                            error: &refused) { readable in
            do {
                let about = try FileManager.default.attributesOfItem(atPath: readable.path)
                size = (about[.size] as? NSNumber)?.intValue ?? 0
                guard size <= GatewayClient.maxFileBytes else { throw AttachmentImport.Problem.tooLarge(name) }
                try FileManager.default.copyItem(at: readable, to: target)
            } catch {
                problem = error
            }
        }
        if let error = (refused as Error?) ?? problem {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return (target, size)
    }
}

/// A video from the photo library, handed over as a file.
private struct ProjectVideo: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { SentTransferredFile($0.url) } importing: { received in
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("Attachments/\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let target = folder.appendingPathComponent(received.file.lastPathComponent)
            try FileManager.default.copyItem(at: received.file, to: target)
            return ProjectVideo(url: target)
        }
    }

    /// Named like the chat's videos from the library.
    static func copy(of item: PhotosPickerItem, index: Int) async throws -> LKPendingAttachment {
        guard let video = try await item.loadTransferable(type: ProjectVideo.self) else {
            throw AttachmentImport.Problem.unreadable
        }
        let format = DateFormatter()
        format.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let ext = video.url.pathExtension.isEmpty ? "mov" : video.url.pathExtension
        let name = "Video \(format.string(from: Date()))" + (index > 0 ? " \(index + 1)" : "") + ".\(ext)"
        let url = video.url.deletingLastPathComponent().appendingPathComponent(name)
        do {
            try FileManager.default.moveItem(at: video.url, to: url)
            let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
            guard size <= GatewayClient.maxFileBytes else { throw AttachmentImport.Problem.tooLarge(name) }
            let mime = UTType(filenameExtension: ext)?.preferredMIMEType ?? "video/quicktime"
            return LKPendingAttachment(url: url, name: name, mime: mime, size: size)
        } catch {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            throw error
        }
    }
}

// MARK: - Asking for it

/// What the Add menu, or pressing and holding a file, asked for. `addingProjectFiles` shows it.
struct ProjectAddRequest {
    var files = false
    var photos = false
    var camera = false
    var note: ProjectNoteTarget?
    var removing: ProjectFile?

    var isShowing: Bool { files || photos || camera || note != nil || removing != nil }
}

/// The text editor's file: nil for a new one.
struct ProjectNoteTarget: Identifiable {
    let id = UUID()
    let file: ProjectFile?
}

// MARK: - Choosing files

// The Files picker opens where it was last, often inside On My iPhone, and no app can ask it for the list of
// places (`directoryURL` only takes a folder). So the menu row names the cloud ones, and the first time says
// how to get to them.

/// "Choose Files" in an attach menu.
struct ChooseFilesButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text("Choose Files")
            Text("Google Drive, Dropbox")  // longer wraps to a third line
            Image(systemName: "folder")
        }
    }
}

extension View {
    /// The Files picker for any number of files, with the one-time hint before it on iPhone and iPad.
    func choosingFiles(isPresented: Binding<Bool>,
                       onCompletion: @escaping (Result<[URL], Error>) -> Void) -> some View {
        modifier(ChoosingFiles(isPresented: isPresented, onCompletion: onCompletion))
    }
}

private struct ChoosingFiles: ViewModifier {
    @Binding var isPresented: Bool
    let onCompletion: (Result<[URL], Error>) -> Void
    #if os(iOS)
    @AppStorage("chooseFilesHintSeen") private var seen = false
    #else
    private let seen = true
    #endif

    func body(content: Content) -> some View {
        content
            .fileImporter(isPresented: Binding(get: { isPresented && seen }, set: { isPresented = $0 }),
                          allowedContentTypes: [.item], allowsMultipleSelection: true, onCompletion: onCompletion)
            #if os(iOS)
            // Its buttons say what happens next, so closing it sets nothing by itself.
            .alert("Google Drive or Dropbox?",
                   isPresented: Binding(get: { isPresented && !seen }, set: { _ in })) {
                Button("Choose Files") { seen = true }
                Button("Cancel", role: .cancel) { isPresented = false }
            } message: {
                Text("In Files, tap Browse until you see Locations. Not listed? Tap •••, then Edit, and switch "
                     + "it on. Its app needs to be on your iPhone.")
            }
            #endif
    }
}

/// "Add" at the top of the Files tab.
struct ProjectAddMenu: View {
    @Binding var request: ProjectAddRequest
    /// A private project can also take a copy of an earlier chat (an ordinary project's chats are added from the
    /// chat itself).
    var addChat: (() -> Void)? = nil
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Menu {
            ChooseFilesButton { request.files = true }
            Button("Photo Library", systemImage: "photo.on.rectangle") { request.photos = true }
            #if os(iOS)
            if CameraPicker.isAvailable {
                Button("Take Photo", systemImage: "camera") { request.camera = true }
            }
            #endif
            Button("New Text File", systemImage: "doc.badge.plus") { request.note = ProjectNoteTarget(file: nil) }
            if let addChat { Button("A Chat", systemImage: "text.bubble", action: addChat) }
        } label: {
            HStack(spacing: LK.Spacing.sm) {
                Image(systemName: "plus").accessibilityHidden(true)
                Text("Add")
            }
            .font(LK.Typography.body.weight(.semibold))
            .foregroundStyle(isEnabled ? AnyShapeStyle(LK.Palette.accent) : AnyShapeStyle(.secondary))
            .frame(maxWidth: .infinity, minHeight: 24)
            .lkSoftCard()
        }
        .menuOrder(.fixed)
        .buttonStyle(.lkPressable)
        .accessibilityLabel("Add a file")
    }
}

extension View {
    /// The pickers, the text editor and "Remove from Project?" for a project's files.
    func addingProjectFiles(_ request: Binding<ProjectAddRequest>, to project: ProjectKey, gateway: GatewayClient,
                            changed: @escaping () -> Void, failed: @escaping (String) -> Void) -> some View {
        modifier(ProjectAddingModifier(request: request, project: project, gateway: gateway,
                                       changed: changed, failed: failed))
    }
}

private struct ProjectAddingModifier: ViewModifier {
    @Binding var request: ProjectAddRequest
    let project: ProjectKey
    let gateway: GatewayClient
    let changed: () -> Void
    let failed: (String) -> Void
    @State private var photos: [PhotosPickerItem] = []

    func body(content: Content) -> some View {
        content
            .choosingFiles(isPresented: $request.files) { result in
                switch result {
                case .success(let urls):
                    ProjectUploads.shared.add(urls.map { ProjectUploads.Source.file($0) }, to: project, through: gateway)
                case .failure(let error):
                    failed(error.localizedDescription)
                }
            }
            .photosPicker(isPresented: $request.photos, selection: $photos, matching: .any(of: [.images, .videos]))
            .onChange(of: photos) { _, items in
                guard !items.isEmpty else { return }
                photos = []
                let chosen = items.enumerated().map { ProjectUploads.Source.photo($0.element, index: $0.offset) }
                ProjectUploads.shared.add(chosen, to: project, through: gateway)
            }
            #if os(iOS)
            .fullScreenCover(isPresented: $request.camera) {
                CameraPicker { image in
                    do {
                        let taken = try AttachmentImport.fromCamera(image)
                        ProjectUploads.shared.add([.copied(taken)], to: project, through: gateway)
                    } catch {
                        ProjectUploads.shared.fail("Photo", error.localizedDescription, in: project)
                    }
                }
                .ignoresSafeArea()
            }
            #endif
            .sheet(item: $request.note, onDismiss: changed) { target in
                ProjectNoteEditor(gateway: gateway, projectId: project.projectId, file: target.file)
            }
            .confirmationDialog("Remove \(request.removing?.name ?? "this file") from this project?",
                                isPresented: Binding(get: { request.removing != nil },
                                                     set: { if !$0 { request.removing = nil } }),
                                titleVisibility: .visible, presenting: request.removing) { file in
                Button("Remove from Project", role: .destructive) { remove(file) }
            } message: { _ in
                Text("It comes off this project. Messages it was sent with keep it.")
            }
    }

    private func remove(_ file: ProjectFile) {
        Task {
            do {
                try await gateway.removeProjectFile(file.file_id, from: project.projectId)
                changed()
            } catch {
                failed((error as? HostError)?.reason ?? error.localizedDescription)
            }
        }
    }
}

// MARK: - On its way

/// A file being added: how far it is, or why it didn't make it.
struct ProjectUploadRow: View {
    let item: ProjectUploads.Item
    var connected = true
    /// Ask before taking it away: it's the only copy.
    var asksFirst = false
    /// nil: it can't be tried again now.
    let retry: (() -> Void)?
    /// Cancel while it's on its way, Dismiss once it has failed.
    let remove: () -> Void
    @State private var asking = false

    private var failed: Bool {
        if case .failed = item.stage { return true }
        return false
    }

    private var onItsWay: Bool {
        switch item.stage {
        case .waiting, .preparing, .sending: return true
        case .added, .failed: return false
        }
    }

    private func ask() {
        if asksFirst { asking = true } else { remove() }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            VStack(alignment: .leading, spacing: LK.Spacing.xs) {
                Text(item.name)
                    .font(LK.Typography.subheadline.weight(.semibold))
                    .lineLimit(2)
                    .truncationMode(.middle)
                stage
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            if failed {
                LKFlow(spacing: LK.Spacing.sm, lineSpacing: 0) {
                    if let retry {
                        LKPillButton("Try Again", filled: true, action: retry)
                            .accessibilityLabel("Try adding \(item.name) again")
                    }
                    LKPillButton("Dismiss", action: ask)
                        .accessibilityLabel("Dismiss \(item.name)")
                }
            } else if onItsWay {
                LKPillButton("Cancel", action: ask)
                    .accessibilityLabel("Cancel adding \(item.name)")
            }
        }
        .lkSoftCard(padding: 12, tint: failed ? LK.Palette.warning : nil)
        .confirmationDialog("Delete this photo?", isPresented: $asking, titleVisibility: .visible) {
            Button("Delete Photo", role: .destructive, action: remove)
            Button("Keep", role: .cancel) {}
        } message: {
            Text("This is the only copy: it isn't in your photo library.")
        }
    }

    @ViewBuilder
    private var stage: some View {
        switch item.stage {
        case .waiting:
            words(connected ? "Waiting…" : "Waiting for connection…")
        case .preparing:
            words("Getting it ready…")
        case .sending(let value):
            let done = min(max(value, 0), 1)
            ProgressView(value: done).tint(LK.Palette.accent).accessibilityHidden(true)
            words("Adding… \(Int(done * 100))%")
        case .added:
            words("Added")
        case .failed(let reason):
            Text("Not added. \(reason)")
                .font(LK.Typography.caption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func words(_ text: String) -> some View {
        Text(text).font(LK.Typography.caption).foregroundStyle(.secondary).monospacedDigit()
    }
}
