import Combine
import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

/// Files on their way into a private project, shown with the ordinary project's rows (`ProjectUploadRow`). As
/// `ProjectUploads` they're kept apart from the page, so leaving it loses neither the upload nor what went wrong,
/// but in memory only: nothing is written down or copied, and it all goes when Private locks.
@MainActor
final class PrivateUploads: ObservableObject {
    enum Source {
        /// Picked in Files.
        case file(URL)
        case photo(PhotosPickerItem, index: Int)
        /// Already in memory: a picture just taken, or one that was read and didn't go.
        case picked(PrivatePicked)
    }

    typealias Item = ProjectUploads.Item

    @Published private(set) var items: [Item] = []
    private var sources: [UUID: Source] = [:]
    private var tasks: [UUID: Task<Void, Never>] = [:]
    /// One at a time per project, in the order they were chosen.
    private var queues: [String: Task<Void, Never>] = [:]
    /// Picked files the app holds access to until they're read (or the row goes).
    private var held: [UUID: URL] = [:]
    private weak var client: PrivateClient?
    private var watching: AnyCancellable?

    init(client: PrivateClient) {
        self.client = client
        watching = client.$unlocked.sink { [weak self] unlocked in
            if !unlocked { self?.wipe() }
        }
    }

    func rows(in projectId: String) -> [Item] { items.filter { $0.project.projectId == projectId } }

    func failures(in projectId: String) -> Int {
        rows(in: projectId).filter { if case .failed = $0.stage { true } else { false } }.count
    }

    func canRetry(_ item: Item) -> Bool { sources[item.id] != nil }

    /// Taking the row away would lose the only copy (a picture just taken).
    func asksBeforeRemoving(_ item: Item) -> Bool { item.onlyCopy && sources[item.id] != nil }

    func add(_ chosen: [Source], to projectId: String) {
        for source in chosen {
            var item = Item(project: ProjectKey(instanceId: "", projectId: projectId), name: Self.name(of: source))
            if case .picked = source { item.onlyCopy = true }
            sources[item.id] = source
            // Taken now, not when its turn comes: the picker's permission is for right after picking.
            if case .file(let url) = source, url.startAccessingSecurityScopedResource() { held[item.id] = url }
            items.append(item)
            enqueue(item.id, in: projectId)
        }
    }

    /// Something that never got as far as uploading.
    func fail(_ name: String, _ reason: String, in projectId: String) {
        items.append(Item(project: ProjectKey(instanceId: "", projectId: projectId), name: name, stage: .failed(reason)))
        LKSpoken.now("Couldn't add \(name). \(reason)")
    }

    func retry(_ item: Item) {
        guard sources[item.id] != nil, let now = items.first(where: { $0.id == item.id }),
              case .failed = now.stage else { return }
        update(item.id) { $0.stage = .waiting }
        enqueue(item.id, in: item.project.projectId)
    }

    /// Takes rows away: cancelled or dismissed.
    func clear(_ ids: Set<UUID>) {
        for id in ids {
            tasks.removeValue(forKey: id)?.cancel()
            release(id)
        }
        items.removeAll { ids.contains($0.id) }
    }

    /// The project is gone.
    func forget(_ projectId: String) { clear(Set(rows(in: projectId).map(\.id))) }

    private func wipe() {
        clear(Set(items.map(\.id)))
        queues = [:]
    }

    private func release(_ id: UUID) {
        sources[id] = nil
        held.removeValue(forKey: id)?.stopAccessingSecurityScopedResource()
    }

    private func enqueue(_ id: UUID, in projectId: String) {
        let before = queues[projectId]
        let task = Task { [weak self] in
            await before?.value
            await self?.send(id)
        }
        tasks[id] = task
        queues[projectId] = task
    }

    /// One file. A failure stays on its row and the next one goes on.
    private func send(_ id: UUID) async {
        guard !Task.isCancelled, let client, let item = items.first(where: { $0.id == id }),
              let source = sources[id] else { return }
        var name = item.name
        do {
            update(id) { $0.stage = .preparing }
            let picked = try await read(source)
            guard sources[id] != nil else { return }
            sources[id] = .picked(picked)
            held.removeValue(forKey: id)?.stopAccessingSecurityScopedResource()
            name = picked.name
            update(id) { $0.name = picked.name; $0.stage = .sending(0) }
            try await client.upload(picked.data, name: picked.name, mime: picked.mime,
                                    toProject: item.project.projectId) { [weak self] value in
                self?.update(id) { if case .sending = $0.stage { $0.stage = .sending(value) } }
            }
            let there = sources[id] != nil
            clear([id])
            if there { LKSpoken.now("Added \(name)") }
        } catch {
            guard sources[id] != nil else { return }
            // Trying again can't make it smaller: no Try Again.
            if (error as? PrivateError)?.code == PrivateError.tooLarge.code { release(id) }
            let reason = PrivatePicked.words(error)
            update(id) { $0.stage = .failed(reason) }
            LKSpoken.now("Couldn't add \(name). \(reason)")
        }
    }

    private func read(_ source: Source) async throws -> PrivatePicked {
        switch source {
        case .file(let url): return try await PrivatePicked.read(url)
        case .photo(let item, let index): return try await PrivatePicked.photo(item, index: index)
        case .picked(let picked): return picked
        }
    }

    private func update(_ id: UUID, _ change: (inout Item) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[index])
    }

    private static func name(of source: Source) -> String {
        switch source {
        case .file(let url): return url.lastPathComponent
        case .photo(let item, let index):
            let kind = item.supportedContentTypes.first?.conforms(to: .movie) == true ? "Video" : "Photo"
            return index > 0 ? "\(kind) \(index + 1)" : kind
        case .picked(let picked): return picked.name
        }
    }
}
