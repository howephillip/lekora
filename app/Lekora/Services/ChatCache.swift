import Foundation

/// What the phone keeps of one host's chats between launches (docs/chat-history.md).
/// A cache only: the host has everything, and a new phone gets it back from there.
public struct ChatCache: Codable, Equatable {
    public var instanceId: String
    /// Highest change number seen: the next `hello` asks only for what changed after it.
    public var rev: Int
    /// Highest seq seen (for hosts from before chat history).
    public var lastSeq: Int
    public var entries: [ChatEntry]
    public var completeProfiles: [String]
    /// Read markers per agent, and whether the host keeps them.
    public var read: [String: Int]
    public var hostTracksRead: Bool
    /// The host's agents when last connected, so the chat can show before reconnecting.
    public var profiles: [ProfileData]
    /// The host's group chats when last connected (docs/group-chats.md).
    public var groups: [GroupData]? = nil
    /// Each chat's Status Updates setting when last connected (docs/status-updates.md).
    public var statusUpdates: [String: String]? = nil
    /// Each agent's latest and recent chats from any app, for Home (docs/continuity.md).
    public var overview: [AgentChatsOverview]? = nil
    /// Lekora may continue chats from other apps (`hello.ack.continuity_allowed`).
    public var continuityAllowed: Bool? = nil
    /// The instance's projects, so Home's row is there straight away (docs/projects.md).
    public var projects: [ProjectSummary]? = nil
    /// The instance keeps several chats per agent (docs/multiple-chats.md), so New Chat works offline too.
    public var multipleChats: Bool? = nil
    public var liveChats: [LiveChat]? = nil
    /// Chats made here that the instance hasn't heard of yet: key -> the project it starts in ("" none).
    public var newChats: [String: String]? = nil

    /// Messages kept per chat; older ones load from the host when scrolling up.
    public static let messagesPerAgent = 300
    /// Fewer for the chats beside an agent's main one: there can be many.
    public static let messagesPerExtraChat = 100
}

/// Reads and writes `ChatCache` files: one per host, in the app's private storage.
public struct ChatCacheStore: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// Application Support/Lekora (iOS keeps it private to the app).
    public static var standard: ChatCacheStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return ChatCacheStore(directory: base.appendingPathComponent("Lekora", isDirectory: true))
    }

    private func url(for instanceId: String) -> URL {
        let safe = instanceId.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
        return directory.appendingPathComponent("chat-\(safe).json")
    }

    /// Everything in one line, away from the main thread: the newest copy lands last, and nothing still on its
    /// way brings back a copy that was deleted.
    private static let line = DispatchQueue(label: "Lekora.chatCache", qos: .userInitiated)

    public func load(instanceId: String) -> ChatCache? {
        Self.line.sync {
            guard let data = try? Data(contentsOf: url(for: instanceId)),
                  let cache = try? JSONDecoder().decode(ChatCache.self, from: data),
                  cache.instanceId == instanceId else { return nil }
            return cache
        }
    }

    /// Written when this returns (the app is going to the background).
    public func save(_ cache: ChatCache) {
        Self.line.sync { write(cache) }
    }

    /// Written in a moment, without holding up the screen.
    public func saveSoon(_ cache: ChatCache) {
        Self.line.async { write(cache) }
    }

    private func write(_ cache: ChatCache) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(cache)
            try data.write(to: url(for: cache.instanceId), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            // A cache that can't be written only costs a fuller catch-up next launch.
        }
    }

    public func delete(instanceId: String) {
        Self.line.sync { try? FileManager.default.removeItem(at: url(for: instanceId)) }
    }
}

// MARK: - Messages on their way (docs/message-delivery.md)

/// A photo, file or recording that goes with a message.
public struct OutgoingFile: Codable, Equatable, Sendable {
    /// Its id in the chat until the instance has it.
    public let localId: String
    public let name: String
    public let mime: String
    public let size: Int
    /// The phone's copy, inside the message's folder; nil when it was on the instance already.
    public var stored: String?
    /// Set once the instance has the file.
    public var uploaded: ChatFile?
    /// The document it's a copy of, said when it's uploaded.
    public var copyOf: String?

    static let localPrefix = "local-"

    public init(name: String, mime: String, size: Int, stored: String?) {
        localId = Self.localPrefix + UUID().uuidString
        self.name = name
        self.mime = mime
        self.size = size
        self.stored = stored
    }

    public init(from decoder: Decoder) throws {
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        localId = try saved.decode(String.self, forKey: .localId)
        name = try saved.decodeIfPresent(String.self, forKey: .name) ?? "file"
        mime = try saved.decodeIfPresent(String.self, forKey: .mime) ?? "application/octet-stream"
        size = try saved.decodeIfPresent(Int.self, forKey: .size) ?? 0
        stored = try saved.decodeIfPresent(String.self, forKey: .stored)
        uploaded = try saved.decodeIfPresent(ChatFile.self, forKey: .uploaded)
        copyOf = try saved.decodeIfPresent(String.self, forKey: .copyOf)
    }

    public init(uploaded: ChatFile) {
        self.init(name: uploaded.name, mime: uploaded.mime, size: uploaded.size, stored: nil)
        self.uploaded = uploaded
    }

    /// As the chat shows it.
    public var shown: ChatFile {
        if let uploaded { return uploaded }
        let kind = ["image", "video", "audio"].first { mime.hasPrefix($0 + "/") } ?? "document"
        return ChatFile(file_id: localId, name: name, mime: mime, size: size, kind: kind)
    }
}

/// A message written on this phone, kept until the instance says it has it.
public struct OutgoingMessage: Codable, Equatable, Identifiable, Sendable {
    public enum State: String, Codable, Sendable {
        /// Not sent yet, or safe to send again: goes out by itself as soon as it can.
        case waiting
        /// Given to a connection; the instance hasn't answered yet.
        case handed
        /// The connection was lost before the answer, and sending it again could do it twice: the user decides.
        case unsure
        /// Refused, or its file couldn't be sent: the user decides.
        case failed
    }

    /// The `chat.send` id, which comes back as `client_id`.
    public let id: String
    public let instanceId: String
    /// The chat it's for (`ChatKey`); the instance may move it to another one.
    public var profileId: String
    public let createdAt: Date
    public let text: String
    public var files: [OutgoingFile] = []
    public var voice: VoiceDetails?
    /// Said in a hands-free call that's still going.
    public var handsFree = false
    public var heard: String?
    public var about: ArtifactCard?
    public var review: [ReviewComment]?
    /// The first message of a new chat: the project it starts in (protocol.md §37).
    public var projectId: String?
    /// An approval or an answer to a question: never sent later by itself, when it could answer something else.
    public var onlyByHand = false
    public var state: State = .waiting
    /// How often it was given to a connection.
    public var handovers = 0
    /// How often its files were cut off on the way.
    public var cutUploads = 0
    public var reason: String?

    var handedBefore: Bool { handovers > 0 }

    public init(id: String = UUID().uuidString, instanceId: String, profileId: String, createdAt: Date = Date(), text: String) {
        self.id = id
        self.instanceId = instanceId
        self.profileId = profileId
        self.createdAt = createdAt
        self.text = text
    }

    /// From any version of the app: what it doesn't know takes the careful value.
    public init(from decoder: Decoder) throws {
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        id = try saved.decode(String.self, forKey: .id)
        instanceId = try saved.decode(String.self, forKey: .instanceId)
        profileId = try saved.decode(String.self, forKey: .profileId)
        createdAt = try saved.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        text = try saved.decodeIfPresent(String.self, forKey: .text) ?? ""
        files = try saved.decodeIfPresent([OutgoingFile].self, forKey: .files) ?? []
        voice = try saved.decodeIfPresent(VoiceDetails.self, forKey: .voice)
        handsFree = try saved.decodeIfPresent(Bool.self, forKey: .handsFree) ?? false
        heard = try saved.decodeIfPresent(String.self, forKey: .heard)
        about = try saved.decodeIfPresent(ArtifactCard.self, forKey: .about)
        review = try saved.decodeIfPresent([ReviewComment].self, forKey: .review)
        projectId = try saved.decodeIfPresent(String.self, forKey: .projectId)
        onlyByHand = try saved.decodeIfPresent(Bool.self, forKey: .onlyByHand) ?? false
        state = try saved.decodeIfPresent(String.self, forKey: .state).flatMap(State.init(rawValue:)) ?? .unsure
        handovers = try saved.decodeIfPresent(Int.self, forKey: .handovers) ?? 0
        cutUploads = try saved.decodeIfPresent(Int.self, forKey: .cutUploads) ?? 0
        reason = try saved.decodeIfPresent(String.self, forKey: .reason)
    }

    /// How its bubble looks.
    var status: ChatEntry.Status {
        switch state {
        case .waiting, .handed: return .sending
        case .unsure: return .unconfirmed
        case .failed: return .failed(reason ?? "it couldn't be sent")
        }
    }
}

/// Unsent text, for one agent's or group's chat.
struct DraftText: Codable, Equatable {
    let instanceId: String
    let profileId: String
    let text: String
}

/// Keeps the messages still on their way, copies of their files, and unsent text: per instance, next to the
/// chat cache and protected the same way.
public struct DeliveryStore: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    private static let writing: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
    private static let protection: [FileAttributeKey: Any] = [
        .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication,
    ]

    private static func safe(_ id: String) -> String {
        id.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
    }

    private func outboxURL(_ instanceId: String) -> URL { directory.appendingPathComponent("outbox-\(Self.safe(instanceId)).json") }
    private func draftsURL(_ instanceId: String) -> URL { directory.appendingPathComponent("drafts-\(Self.safe(instanceId)).json") }

    private var filesRoot: URL { directory.appendingPathComponent("Outgoing", isDirectory: true) }

    private func folder(_ message: OutgoingMessage) -> URL {
        filesRoot.appendingPathComponent(Self.safe(message.instanceId), isDirectory: true)
            .appendingPathComponent(Self.safe(message.id), isDirectory: true)
    }

    // MARK: Messages

    private struct Saved: Decodable {
        let message: OutgoingMessage?
        init(from decoder: Decoder) throws { message = try? OutgoingMessage(from: decoder) }
    }

    /// Nil: there are some, but they can't be read right now (the phone hasn't been unlocked since it started), so
    /// nothing may be written over them. What can't be understood is set aside, never thrown away.
    func messages(instanceId: String) -> [OutgoingMessage]? {
        let url = outboxURL(instanceId)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        guard let data = try? Data(contentsOf: url) else { return nil }
        let saved = try? JSONDecoder().decode([Saved].self, from: data)
        if saved == nil || saved?.contains(where: { $0.message == nil }) == true {
            let aside = directory.appendingPathComponent("outbox-\(Self.safe(instanceId)).unreadable-\(UUID().uuidString).json")
            guard (try? data.write(to: aside, options: Self.writing)) != nil else { return nil }
        }
        return (saved ?? []).compactMap(\.message).filter { $0.instanceId == instanceId }
    }

    /// False: it couldn't be written.
    func save(_ messages: [OutgoingMessage], instanceId: String) -> Bool {
        guard !messages.isEmpty else { return write(nil, to: outboxURL(instanceId)) }
        guard let data = try? JSONEncoder().encode(messages) else { return false }
        return write(data, to: outboxURL(instanceId))
    }

    // MARK: Files

    /// Copies a file into the message's folder (it stays where it was, too). Throws when there's no room for it.
    func keep(_ source: URL, name: String, mime: String, for message: OutgoingMessage) throws -> OutgoingFile {
        let manager = FileManager.default
        let inner = UUID().uuidString
        let place = folder(message).appendingPathComponent(inner, isDirectory: true)
        try manager.createDirectory(at: place, withIntermediateDirectories: true, attributes: Self.protection)
        var root = filesRoot
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
        let last = name.replacingOccurrences(of: "/", with: "_")
        let target = place.appendingPathComponent(last.isEmpty ? "file" : last)
        try manager.copyItem(at: source, to: target)
        try? manager.setAttributes(Self.protection, ofItemAtPath: target.path)
        let size = (try manager.attributesOfItem(atPath: target.path)[.size] as? NSNumber)?.intValue ?? 0
        return OutgoingFile(name: name, mime: mime, size: size, stored: inner + "/" + target.lastPathComponent)
    }

    func url(of file: OutgoingFile, in message: OutgoingMessage) -> URL? {
        guard let stored = file.stored else { return nil }
        let url = folder(message).appendingPathComponent(stored)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func deleteFiles(of message: OutgoingMessage) {
        try? FileManager.default.removeItem(at: folder(message))
    }

    // MARK: Unsent text

    /// Nil: they can't be read right now (see `messages`).
    func drafts(instanceId: String) -> [String: String]? {
        let url = draftsURL(instanceId)
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        guard let data = try? Data(contentsOf: url) else { return nil }
        let saved = (try? JSONDecoder().decode([DraftText].self, from: data)) ?? []
        return Dictionary(saved.filter { $0.instanceId == instanceId }.map { ($0.profileId, $0.text) }, uniquingKeysWith: { _, b in b })
    }

    func save(drafts: [String: String], instanceId: String) {
        let kept = drafts.filter { !$0.value.isEmpty }.sorted { $0.key < $1.key }
            .map { DraftText(instanceId: instanceId, profileId: $0.key, text: $0.value) }
        let data = try? JSONEncoder().encode(kept)
        write(kept.isEmpty ? nil : data, to: draftsURL(instanceId))
    }

    /// The instance was forgotten on purpose.
    func deleteEverything(instanceId: String) {
        try? FileManager.default.removeItem(at: outboxURL(instanceId))
        try? FileManager.default.removeItem(at: draftsURL(instanceId))
        let aside = "outbox-\(Self.safe(instanceId)).unreadable-"
        for file in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        where file.lastPathComponent.hasPrefix(aside) { try? FileManager.default.removeItem(at: file) }
        guard !Self.safe(instanceId).isEmpty else { return }  // would be the folder of every instance
        try? FileManager.default.removeItem(at: filesRoot.appendingPathComponent(Self.safe(instanceId), isDirectory: true))
    }

    @discardableResult
    private func write(_ data: Data?, to url: URL) -> Bool {
        guard let data else {
            try? FileManager.default.removeItem(at: url)
            return !FileManager.default.fileExists(atPath: url.path)
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            try data.write(to: url, options: Self.writing)
            return true
        } catch {
            return false
        }
    }
}
