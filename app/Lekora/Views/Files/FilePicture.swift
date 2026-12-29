import CryptoKit
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// The small square in front of a file's name: its picture for a 3D model or photo, else its symbol
/// (docs/file-viewer.md).
struct FilePicture: View {
    let file: FileToView
    /// The instance the file is on: its pictures are kept, and forgotten, with it.
    var instance: String? = nil
    var side: CGFloat = 42
    var tint: Color = LK.Palette.accent
    /// The file is on its way to be opened: a spinner in the square.
    var busy = false
    /// Files can be fetched now (connected, no call). A picture that didn't come is asked for again when this turns true.
    var ready = true
    /// The file on the phone. Asked only for files small enough to fetch for a picture, once the row is in sight.
    let load: @MainActor (FileToView) async -> URL?
    #if canImport(UIKit)
    @State private var made: UIImage?
    @State private var madeOf: String?
    #endif

    var body: some View {
        RoundedRectangle(cornerRadius: LK.Radius.small, style: .continuous)
            .fill(tint.opacity(0.14))
            .overlay {
                if busy { ProgressView().tint(tint) } else { content }
            }
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: LK.Radius.small, style: .continuous))
            .accessibilityHidden(true)  // the row says what it is
            #if canImport(UIKit)
            .task(id: "\(file.id) \(ready)") {
                guard Self.kind(of: file) != nil, madeOf != file.id else { return }
                if let known = FilePictures.shared.known(file, on: instance) {
                    (made, madeOf) = (known, file.id)
                    return
                }
                guard await Self.settled(), let got = await FilePictures.shared.picture(of: file, on: instance, load: load),
                      !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.2)) { (made, madeOf) = (got, file.id) }
            }
            #endif
    }

    @ViewBuilder
    private var content: some View {
        #if canImport(UIKit)
        if let picture = madeOf == file.id ? made : FilePictures.shared.known(file, on: instance) {
            if Self.kind(of: file) == .photo {
                Image(uiImage: picture).resizable().scaledToFill().transition(.opacity)
            } else {
                Image(uiImage: picture).resizable().scaledToFit().padding(2).transition(.opacity)
            }
        } else {
            symbol
        }
        #else
        symbol
        #endif
    }

    private var symbol: some View {
        Image(systemName: LKFileText.symbol(name: file.name, mime: file.mime))
            .font(.system(size: side * 0.43, weight: .medium))  // stays inside its square
            .foregroundStyle(tint)
    }

    // MARK: Which files get one

    enum Kind { case model, photo }

    /// Bigger files aren't fetched only for a picture.
    static let maxBytes = 10 * 1024 * 1024

    static func kind(of file: FileToView) -> Kind? {
        guard file.size > 0, file.size <= maxBytes else { return nil }
        if FileOpening.of(name: file.name, mime: file.mime) == .model {
            // A CAD file takes a web view and seconds to read: too much for a row's picture.
            let ending = (FileKind.fullName(file.name, mime: file.mime) as NSString).pathExtension.lowercased()
            return CADReader.extensions.contains(ending) ? nil : .model
        }
        return LKFileText.isPhoto(name: file.name, mime: file.mime) ? .photo : nil
    }

    /// Scrolling past doesn't fetch or draw anything (as with artifacts' pictures).
    private static func settled() async -> Bool {
        (try? await Task.sleep(nanoseconds: 250_000_000)) != nil
    }
}

#if canImport(UIKit)
/// Makes the rows' pictures, one at a time, and keeps them: in memory, and in the caches folder until iOS clears it or
/// the instance is forgotten.
@MainActor
final class FilePictures {
    static let shared = FilePictures()
    /// Enough for the largest square on the sharpest screen.
    nonisolated static let pixels = 200
    /// Changed when older pictures shouldn't be shown any more.
    nonisolated private static let series = "m1-"

    private let memory: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 16 * 1024 * 1024
        return cache
    }()
    private let folder: URL
    private var busy = false
    /// How many times an instance was forgotten: a picture made meanwhile isn't kept.
    private var forgotten = 0
    /// How many times the app went to the background, where iOS draws nothing: a picture begun before may be blank.
    private var away = 0
    private let inBackground: () -> Bool
    private var waiting: [(id: UUID, go: CheckedContinuation<Bool, Never>)] = []

    init(folder: URL? = nil, center: NotificationCenter = .default,
         inBackground: @escaping () -> Bool = { UIApplication.shared.applicationState == .background }) {
        self.folder = folder ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Lekora/file-pictures", isDirectory: true)
        self.inBackground = inBackground
        center.addObserver(self, selector: #selector(wentAway), name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    @objc private func wentAway() { away += 1 }

    /// The picture, if it's in memory: shown at once.
    func known(_ file: FileToView, on instance: String?) -> UIImage? {
        memory.object(forKey: Self.key(file, on: instance) as NSString)
    }

    /// The picture, or nil: it can't be made (then it isn't tried again for a day), or not now (the file isn't on the
    /// phone and can't be fetched, or the row went out of sight before its turn).
    func picture(of file: FileToView, on instance: String?, load: @MainActor (FileToView) async -> URL?) async -> UIImage? {
        guard let kind = FilePicture.kind(of: file) else { return nil }
        let key = Self.key(file, on: instance)
        let place = Self.place(file, on: instance, in: folder)
        if let kept = await kept(key, place) { return kept }
        guard await myTurn() else { return nil }
        defer { nextTurn() }
        if let kept = await kept(key, place) { return kept }  // made while this one waited
        guard !Task.isCancelled, !Self.failedLately(place), let url = await load(file), !Task.isCancelled, !inBackground()
        else { return nil }
        // Left behind when a file can't be drawn, or takes the app down with it: opening the screen again doesn't try it again.
        let before = (forgotten, away)
        await Self.write(nil, to: place)
        let picture = await Self.make(kind, from: url, name: FileKind.fullName(file.name, mime: file.mime))
        let drawn = !inBackground() && away == before.1
        if drawn, let picture { await Self.write(picture, to: place) }
        guard drawn, forgotten == before.0 else {  // not now: made again when the row is next in sight
            try? FileManager.default.removeItem(at: place)
            return nil
        }
        if let picture { remember(picture, key) }
        return picture
    }

    /// The instance was forgotten: its pictures go. Other instances' stay (in memory they're simply read again).
    func forget(instanceId: String) {
        forgotten += 1
        memory.removeAllObjects()
        try? FileManager.default.removeItem(at: Self.folder(of: instanceId, in: folder))
    }

    // MARK: Making one

    private static func make(_ kind: FilePicture.Kind, from url: URL, name: String) async -> UIImage? {
        switch kind {
        case .photo:
            return await Task.detached(priority: .utility) { LKThumbnail.make(from: url, maxPixels: CGFloat(pixels) * 1.5) }.value
        case .model:
            let read = await Task.detached(priority: .utility) { () -> (Model3D, ModelFacts)? in
                guard let model = try? ModelReader.read(url, name: name) else { return nil }
                return (model, ModelFacts(model))
            }.value
            guard let (model, facts) = read else { return nil }
            return await ModelRender.makePicture(of: model, facts: facts, pixels: pixels).map { UIImage(cgImage: $0) }
        }
    }

    // MARK: One at a time

    /// False: the row went out of sight before its turn came.
    private func myTurn() async -> Bool {
        guard busy else {
            busy = true
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { go in
                if Task.isCancelled { go.resume(returning: false) } else { waiting.append((id, go)) }
            }
        } onCancel: {
            Task { @MainActor in self.leave(id) }
        }
    }

    private func leave(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).go.resume(returning: false)
    }

    private func nextTurn() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().go.resume(returning: true) }
    }

    // MARK: Keeping them

    private func remember(_ picture: UIImage, _ key: String) {
        memory.setObject(picture, forKey: key as NSString,
                         cost: Int(picture.size.width * picture.scale * picture.size.height * picture.scale) * 4)
    }

    private func kept(_ key: String, _ place: URL) async -> UIImage? {
        if let picture = memory.object(forKey: key as NSString) { return picture }
        guard let picture = await Self.read(place) else { return nil }
        remember(picture, key)
        return picture
    }

    nonisolated private static func key(_ file: FileToView, on instance: String?) -> String {
        "\(instance ?? "")\n\(file.id)\n\(file.size)"
    }

    /// Names come from the instance (a board's, a file's): only their fingerprints are used on the disk.
    nonisolated private static func folder(of instance: String?, in root: URL) -> URL {
        root.appendingPathComponent(fingerprint(instance ?? ""), isDirectory: true)
    }

    nonisolated private static func place(_ file: FileToView, on instance: String?, in root: URL) -> URL {
        folder(of: instance, in: root).appendingPathComponent(series + fingerprint("\(file.id)\n\(file.size)") + ".png")
    }

    nonisolated private static func fingerprint(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// An empty file in the picture's place, less than a day old.
    nonisolated private static func failedLately(_ place: URL) -> Bool {
        guard let found = try? FileManager.default.attributesOfItem(atPath: place.path), let date = found[.modificationDate] as? Date
        else { return false }
        return (found[.size] as? NSNumber)?.intValue == 0 && date.timeIntervalSinceNow > -86_400
    }

    nonisolated private static func read(_ place: URL) async -> UIImage? {
        await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let data = try? Data(contentsOf: place), !data.isEmpty, let picture = UIImage(data: data) else { return nil }
            return picture.preparingForDisplay() ?? picture
        }.value
    }

    /// nil: tried (see `failedLately`).
    nonisolated private static func write(_ picture: UIImage?, to place: URL) async {
        await Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? (picture?.pngData() ?? Data()).write(to: place, options: .atomic)
        }.value
    }
}
#endif

// MARK: - Files from the chat and the Board

extension FileToView {
    init(_ file: ChatFile) {
        self.init(id: "chat-\(file.file_id)", name: file.name, mime: file.mime, size: file.size)
    }

    init(_ file: KanbanFile, of taskId: String, on board: String) {
        self.init(id: "task-\(board)-\(taskId)-\(file.id)", name: file.name, mime: file.mime, size: file.size)
    }

    /// "3D model · 493 KB · Juniper"
    func words(by who: String? = nil) -> String {
        [FileWords.kind(name: name, mime: mime), LKFileText.size(size), who].compactMap { $0 }.joined(separator: " · ")
    }

    /// For VoiceOver: "water_bottle_body.stl, 3D model, 493 KB, from Juniper"
    func spoken(by who: String? = nil) -> String {
        [name, FileWords.kind(name: name, mime: mime), LKFileText.size(size), who.map { "from \($0 == "You" ? "you" : $0)" }]
            .compactMap { $0 }.joined(separator: ", ")
    }

    /// The iPhone's own preview needs the file first: the row waits with a spinner. Lekora's viewer opens at once and
    /// loads inside.
    var opensOnceHere: Bool { FileOpening.of(name: name, mime: mime) == .iPhone }
}

extension FilesToView {
    private static let gone = HostError(code: "UNKNOWN_FILE", reason: "This file isn't here any more.")

    /// A message's files, in the order they're shown (photos first), without the audio, which plays in the chat.
    @MainActor
    init(_ files: [ChatFile], first: ChatFile, from gateway: GatewayClient) {
        let shown = Self.shown(files)
        let copies = UnsentCopies(shown, from: gateway)
        self.init(files: shown.map { FileToView($0) }, first: FileToView(first).id) { wanted in
            guard let file = shown.first(where: { FileToView($0).id == wanted.id }) else { throw Self.gone }
            guard UnsentCopies.isUnsent(file) else { return try await gateway.fileURL(for: file) }
            // Hermes doesn't know it by this id, now or later: only the phone has it.
            guard let url = copies?.urls[file.file_id] ?? gateway.cachedFileURL(file) else { throw Self.gone }
            return url
        }
    }

    static func shown(_ files: [ChatFile]) -> [ChatFile] {
        let files = files.filter { $0.kind != "audio" }
        return files.filter(\.isPhoto) + files.filter { !$0.isPhoto }
    }

    /// A task's files, in the order they're shown.
    @MainActor
    init(_ files: [KanbanFile], first: KanbanFile, of taskId: String, on board: String, from gateway: GatewayClient) {
        let ids = files.map { FileToView($0, of: taskId, on: board) }
        self.init(files: ids, first: FileToView(first, of: taskId, on: board).id) { wanted in
            guard let index = ids.firstIndex(where: { $0.id == wanted.id }) else { throw Self.gone }
            return try await gateway.taskFile(files[index], of: taskId, on: board)
        }
    }

    /// A tap on a row. Lekora's viewer opens at once and loads inside; for the iPhone's own kinds the row waits with a
    /// spinner until the file is here (`waiting`: its id). It only opens if nobody let go of it meanwhile (`letsGo`).
    @MainActor
    func open(in opened: Binding<FilesToView?>, waiting: Binding<String?>, here: Bool, failed: @escaping (Error) -> Void) {
        guard waiting.wrappedValue != first else { return }
        guard !here, let file = files.first(where: { $0.id == first }), file.opensOnceHere else {
            waiting.wrappedValue = nil
            opened.wrappedValue = self
            return
        }
        waiting.wrappedValue = first
        Task {
            do {
                _ = try await load(file)
                guard waiting.wrappedValue == first else { return }
                opened.wrappedValue = self
            } catch {
                guard waiting.wrappedValue == first else { return }
                failed(error)
            }
            waiting.wrappedValue = nil
        }
    }
}

/// Copies of a message's files that Hermes doesn't have yet, for as long as the viewer shows them: the chat's own copies
/// are deleted the moment the message is delivered, which may be while one is open. The copies go with the viewer.
private final class UnsentCopies: Sendable {
    /// Emptied once per launch, in case the app was closed with the viewer open.
    private static let root: URL = {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("UnsentFiles", isDirectory: true)
        try? FileManager.default.removeItem(at: root)
        return root
    }()
    private let folder: URL
    /// By the file's id.
    let urls: [String: URL]

    static func isUnsent(_ file: ChatFile) -> Bool { file.file_id.hasPrefix(OutgoingFile.localPrefix) }

    /// nil: all of them are on the instance.
    @MainActor
    init?(_ files: [ChatFile], from gateway: GatewayClient) {
        let unsent = files.filter(Self.isUnsent)
        guard !unsent.isEmpty else { return nil }
        folder = Self.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var urls: [String: URL] = [:]
        for (index, file) in unsent.enumerated() {
            guard let own = gateway.cachedFileURL(file) else { continue }
            let place = folder.appendingPathComponent("\(index)", isDirectory: true)  // two may have the same name
            let copy = place.appendingPathComponent(own.lastPathComponent)
            do {
                try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: own, to: copy)  // takes no time or room on the iPhone's disk
                urls[file.file_id] = copy
            } catch { continue }  // the chat's own copy, while it's there
        }
        self.urls = urls
    }

    deinit { try? FileManager.default.removeItem(at: folder) }
}

extension View {
    /// Gone back, another chat, or something else begun (one of `elsewhere` turned true): the file on its way doesn't
    /// open by itself.
    func letsGo(of waiting: Binding<String?>, elsewhere: [Bool], chat: String = "") -> some View {
        onChange(of: elsewhere) { old, now in if zip(old, now).contains(where: { !$0 && $1 }) { waiting.wrappedValue = nil } }
            .onChange(of: chat) { _, _ in waiting.wrappedValue = nil }
            .onDisappear { waiting.wrappedValue = nil }
    }
}

extension GatewayClient {
    /// A file for its row's picture: the phone's copy, else fetched. Nothing during a hands-free call, whose voice needs
    /// the connection and the phone: also not a file that's here already, as it would be read and drawn.
    func pictureFile(_ file: ChatFile) async -> URL? {
        guard callChat == nil else { return nil }
        let url = try? await fileURL(for: file, forPicture: true)
        return callChat == nil ? url : nil
    }

    func pictureFile(_ file: KanbanFile, of taskId: String, on board: String) async -> URL? {
        guard callChat == nil else { return nil }
        let url = try? await taskFile(file, of: taskId, on: board, forPicture: true)
        return callChat == nil ? url : nil
    }
}

extension KanbanFile {
    /// Who put it on the task: "You", an agent's name, or the agent the task is for when Hermes only noted its own tool
    /// ("kanban_complete") or "agent". nil: nobody known.
    func author(assignee: String?, profiles: [ProfileData], isMe: (String) -> Bool) -> String? {
        guard let by, !by.isEmpty else { return nil }
        if isMe(by) { return "You" }
        let unnamed = by.hasPrefix("kanban_") || (by == "agent" && !profiles.contains { $0.profile_id == by })
        return KanbanBoard.agentName(unnamed ? assignee : by, among: profiles)
    }
}
