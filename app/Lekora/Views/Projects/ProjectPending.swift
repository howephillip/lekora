import Foundation

/// What's on its way into a project, kept on the phone so it outlives the app being closed: the files still to
/// be added (the app's copy and a small index) and text that hasn't been saved. Per computer and project.
struct ProjectPending {
    let folder: URL

    /// Application Support, which iOS doesn't empty by itself.
    static let standard = ProjectPending(folder: FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Lekora/project-pending", isDirectory: true))

    /// One file not yet in its project.
    struct Upload: Codable, Equatable {
        var id: UUID
        var instanceId: String
        var projectId: String
        var name: String
        var onlyCopy: Bool
        /// The file on the computer, once it has arrived there.
        var uploaded: String?
        var failure: String?
        /// The app's copy, by name, in the row's own folder; nil: not made yet.
        var file: String?
        var mime: String?
        var size: Int?
    }

    /// Words typed in the text editor and not saved yet.
    struct Note: Codable, Equatable {
        var name: String
        var text: String
        /// The words as they were when opened.
        var opened: String
        /// The files earlier tries at saving got to the computer.
        var sent: [String]
        var originalGone: Bool
    }

    private static func safe(_ id: String) -> String {
        let kept = id.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
        return kept.isEmpty ? "none" : kept
    }

    private func place(_ kind: String, _ instanceId: String, _ projectId: String? = nil) -> URL {
        var url = folder.appendingPathComponent(kind, isDirectory: true)
            .appendingPathComponent(Self.safe(instanceId), isDirectory: true)
        if let projectId { url.appendPathComponent(Self.safe(projectId), isDirectory: true) }
        return url
    }

    private func make(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var root = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
    }

    private func write<T: Encodable>(_ value: T, to url: URL) {
        do {
            try make(url.deletingLastPathComponent())
            try JSONEncoder().encode(value)
                .write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            // No room left: only what's on screen is kept.
        }
    }

    private func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }

    // MARK: Files

    private func rowFolder(_ id: UUID, _ instanceId: String, _ projectId: String) -> URL {
        place("uploads", instanceId, projectId).appendingPathComponent(id.uuidString, isDirectory: true)
    }

    /// Moves a copy out of the temporary folder, which iOS may empty. As it was when that isn't possible.
    func adopt(_ copy: LKPendingAttachment, row id: UUID, instanceId: String, projectId: String) -> LKPendingAttachment {
        let into = rowFolder(id, instanceId, projectId)
        let target = into.appendingPathComponent(copy.url.lastPathComponent)
        do {
            try make(into)
            try FileManager.default.moveItem(at: copy.url, to: target)
        } catch {
            try? FileManager.default.removeItem(at: into)
            return copy
        }
        try? FileManager.default.removeItem(at: copy.url.deletingLastPathComponent())
        var moved = copy
        moved.url = target
        return moved
    }

    /// The copy an entry names, if it's still there.
    func copy(of upload: Upload) -> URL? {
        guard let file = upload.file else { return nil }
        let url = rowFolder(upload.id, upload.instanceId, upload.projectId).appendingPathComponent(file)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// A project's index, replaced whole; nothing left takes its folder away.
    func keep(_ uploads: [Upload], instanceId: String, projectId: String) {
        let project = place("uploads", instanceId, projectId)
        if uploads.isEmpty {
            try? FileManager.default.removeItem(at: project)
        } else {
            write(uploads, to: project.appendingPathComponent("index.json"))
        }
    }

    /// Everything kept, each project's in the order it was chosen.
    func uploads() -> [Upload] {
        let root = folder.appendingPathComponent("uploads", isDirectory: true)
        func inside(_ url: URL) -> [URL] {
            (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil))?
                .sorted { $0.path < $1.path } ?? []
        }
        return inside(root).flatMap(inside).flatMap { project in
            read([Upload].self, from: project.appendingPathComponent("index.json")) ?? []
        }
    }

    // MARK: Text not saved yet

    private func noteURL(_ instanceId: String, _ projectId: String, _ fileId: String?) -> URL {
        place("notes", instanceId, projectId)
            .appendingPathComponent(fileId.map(Self.safe).map { "file-" + $0 } ?? "new")
            .appendingPathExtension("json")
    }

    func note(instanceId: String, projectId: String, fileId: String?) -> Note? {
        read(Note.self, from: noteURL(instanceId, projectId, fileId))
    }

    /// nil: nothing to keep any more.
    func keep(_ note: Note?, instanceId: String, projectId: String, fileId: String?) {
        let url = noteURL(instanceId, projectId, fileId)
        if let note { write(note, to: url) } else { try? FileManager.default.removeItem(at: url) }
    }

    // MARK: Letting go

    func forgetNotes(instanceId: String, projectId: String) {
        try? FileManager.default.removeItem(at: place("notes", instanceId, projectId))
    }

    /// The phone forgot this computer.
    func forget(instanceId: String) {
        for kind in ["uploads", "notes"] { try? FileManager.default.removeItem(at: place(kind, instanceId)) }
    }
}
