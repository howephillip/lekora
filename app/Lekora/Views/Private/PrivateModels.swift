import Foundation

// What Private shows (docs/private-chats-wire.md). All of it lives in memory only, inside `PrivateClient`: none of
// it is ever written to disk, cached, logged, put in UserDefaults or kept as a draft, and nothing may start: these
// types are `Codable` only for the wire. They print as their type name alone, so words can't slip into a log.

/// A private thing: printing or dumping it shows nothing of what's in it.
protocol PrivateValue: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {}

extension PrivateValue {
    var description: String { "\(Self.self)(private)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: []) }
}

/// The wire's dates: ISO 8601 UTC, with or without fractions of a second.
enum PrivateDate {
    static func parse(_ text: String) -> Date? {
        (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(text, strategy: .iso8601))
    }
}

// MARK: - Errors

struct PrivateError: Error, LocalizedError, Equatable, Sendable {
    /// The wire's code (`PIN_WRONG`, `UNKNOWN_CHAT`, …), or `DISCONNECTED`, `TIMEOUT`, `CLIENT` from the phone.
    let code: String
    /// Plain words to show.
    let reason: String
    var waitSeconds: Int? = nil
    var triesLeft: Int? = nil

    var errorDescription: String? { reason }

    static let locked = PrivateError(code: "PRIVATE_LOCKED", reason: "Private is locked.")
    static let disconnected = PrivateError(code: "DISCONNECTED", reason: "Not connected to the Hermes instance.")
    static let badAnswer = PrivateError(code: "CLIENT", reason: "Your Hermes instance sent an unexpected reply.")
    static let tooLarge = PrivateError(code: "FILE_TOO_LARGE", reason: "Private files can be up to 50 MB.")
}

// MARK: - PIN

/// `private.status`. Nothing in it is secret.
struct PrivatePinState: Codable, Equatable, Sendable {
    var pin_set: Bool
    var unlocked: Bool = false
    /// Too many wrong tries: seconds still to wait (0: none).
    var wait_seconds: Int = 0
    /// This phone was just paired, so it may erase Private and choose a new PIN.
    var can_reset: Bool = false

    init(pin_set: Bool, unlocked: Bool = false, wait_seconds: Int = 0, can_reset: Bool = false) {
        self.pin_set = pin_set
        self.unlocked = unlocked
        self.wait_seconds = wait_seconds
        self.can_reset = can_reset
    }

    private enum Key: String, CodingKey { case pin_set, unlocked, wait_seconds, can_reset }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        pin_set = try c.decode(Bool.self, forKey: .pin_set)
        unlocked = try c.decodeIfPresent(Bool.self, forKey: .unlocked) ?? false
        wait_seconds = try c.decodeIfPresent(Int.self, forKey: .wait_seconds) ?? 0
        can_reset = try c.decodeIfPresent(Bool.self, forKey: .can_reset) ?? false
    }
}

// MARK: - Projects, chats, files

/// A private project (`pp_<32 hex>`).
struct PrivateProject: Codable, Equatable, Hashable, Identifiable, Sendable, PrivateValue {
    let project_id: String
    var name: String
    var goal: String
    /// Its emoji, as an ordinary project's.
    var icon: String
    var created_at: String
    var updated_at: String
    /// How many chats and files it has.
    var chats: Int
    var files: Int

    var id: String { project_id }
    var updated: Date? { PrivateDate.parse(updated_at) }

    init(project_id: String, name: String, goal: String = "", icon: String = ProjectText.defaultIcon,
         created_at: String = "", updated_at: String = "", chats: Int = 0, files: Int = 0) {
        self.project_id = project_id
        self.name = name
        self.goal = goal
        self.icon = icon
        self.created_at = created_at
        self.updated_at = updated_at
        self.chats = chats
        self.files = files
    }

    private enum Key: String, CodingKey { case project_id, name, goal, icon, created_at, updated_at, chats, files }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        project_id = try c.decode(String.self, forKey: .project_id)
        name = try c.decode(String.self, forKey: .name)
        goal = try c.decodeIfPresent(String.self, forKey: .goal) ?? ""
        // An older plugin keeps no emoji.
        let kept = try c.decodeIfPresent(String.self, forKey: .icon) ?? ""
        icon = kept.isEmpty ? ProjectText.defaultIcon : kept
        created_at = try c.decodeIfPresent(String.self, forKey: .created_at) ?? ""
        updated_at = try c.decodeIfPresent(String.self, forKey: .updated_at) ?? ""
        chats = try c.decodeIfPresent(Int.self, forKey: .chats) ?? 0
        files = try c.decodeIfPresent(Int.self, forKey: .files) ?? 0
    }
}

/// A private chat (`<agent>.p-<32 hex>`). It always belongs to one private project.
struct PrivateChat: Codable, Equatable, Hashable, Identifiable, Sendable, PrivateValue {
    let chat_id: String
    let profile_id: String
    let project_id: String
    /// The user's name for it, else the first words said.
    var title: String
    /// The last words.
    var preview: String
    var created_at: String
    var updated_at: String
    /// The agent is replying.
    var working: Bool
    /// Its agent is gone: it can be read, renamed and deleted, not continued.
    var agent_deleted = false
    /// Call cards waiting for the user's OK, and when the last of them runs out (seconds since 1970).
    var waiting = 0
    var waiting_until: Double? = nil
    /// A call is being made for it.
    var calling = false

    var id: String { chat_id }
    var updated: Date? { PrivateDate.parse(updated_at) }
    /// Cards that can still be answered: one runs out without the instance saying so.
    func waiting(at now: Date) -> Int {
        if let waiting_until, waiting_until <= now.timeIntervalSince1970 { return 0 }
        return waiting
    }

    init(chat_id: String, profile_id: String, project_id: String, title: String = "", preview: String = "",
         created_at: String = "", updated_at: String = "", working: Bool = false) {
        self.chat_id = chat_id
        self.profile_id = profile_id
        self.project_id = project_id
        self.title = title
        self.preview = preview
        self.created_at = created_at
        self.updated_at = updated_at
        self.working = working
    }

    private enum Key: String, CodingKey {
        case chat_id, profile_id, project_id, title, preview, created_at, updated_at, working, agent_deleted
        case waiting, waiting_until, calling
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        chat_id = try c.decode(String.self, forKey: .chat_id)
        profile_id = try c.decode(String.self, forKey: .profile_id)
        project_id = try c.decode(String.self, forKey: .project_id)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        preview = try c.decodeIfPresent(String.self, forKey: .preview) ?? ""
        created_at = try c.decodeIfPresent(String.self, forKey: .created_at) ?? ""
        updated_at = try c.decodeIfPresent(String.self, forKey: .updated_at) ?? ""
        working = try c.decodeIfPresent(Bool.self, forKey: .working) ?? false
        agent_deleted = try c.decodeIfPresent(Bool.self, forKey: .agent_deleted) ?? false
        waiting = try c.decodeIfPresent(Int.self, forKey: .waiting) ?? 0
        waiting_until = try c.decodeIfPresent(Double.self, forKey: .waiting_until)
        calling = try c.decodeIfPresent(Bool.self, forKey: .calling) ?? false
    }
}

/// A private project's status line, at a glance, as an ordinary project's card says it: what waits for the user,
/// else who is working, else what's in it and when it was last used.
struct PrivateProjectStatus: Equatable, PrivateValue {
    let line: String
    var needsYou = false

    /// `chats`: the project's. `jobs`: the chats a job is running in. `name`: an agent's.
    init(_ project: PrivateProject, chats: [PrivateChat], jobs: Set<String> = [], name: (String) -> String,
         now: Date = .now, calendar: Calendar = .current) {
        let waiting = chats.reduce(0) { $0 + $1.waiting(at: now) }
        let busy = chats.filter { $0.working || $0.calling || jobs.contains($0.chat_id) }
        if waiting > 0 {
            line = "\(waiting) need\(waiting == 1 ? "s" : "") you"
            needsYou = true
        } else if let first = busy.first {
            let agents = Set(busy.map(\.profile_id))
            if agents.count > 1 {
                line = "\(agents.count) working"
            } else if busy.contains(where: \.working) {
                line = "\(name(first.profile_id)) is working"
            } else if busy.contains(where: \.calling) {
                line = "\(name(first.profile_id)) is on a call"
            } else {
                line = "\(name(first.profile_id)) is running a job"
            }
        } else if project.chats == 0 && project.files == 0 {
            line = "No chats yet"
        } else {
            let held = [project.chats > 0 ? PrivateWords.count(project.chats, "chat") : nil,
                        project.files > 0 ? PrivateWords.count(project.files, "file") : nil]
            // Something said since the list was read is newer than the project's own time.
            let last = ([project.updated] + chats.map(\.updated)).compactMap { $0 }.max()
            let when = last.map { LKTime.listLabel($0, now: now, calendar: calendar) }
            line = (held + [when]).compactMap { $0 }.joined(separator: " · ")
        }
    }
}

/// A file in a private chat or project. Its bytes come from `PrivateClient.data(for:)`, never from a file on the
/// phone: don't hand it to the ordinary file views, which keep copies.
struct PrivateFile: Codable, Equatable, Hashable, Identifiable, Sendable, PrivateValue {
    let file_id: String
    let name: String
    let mime: String
    let size: Int
    /// image | video | audio | document
    let kind: String
    /// upload | chat_copy (an ordinary chat copied in, read-only) | agent (one it made).
    let source: String
    let created_at: String
    /// The agent that made it (its profile id); nil when the user added it. The user can't edit an agent's file.
    var made_by: String? = nil
    /// When it was last written over; nil: never.
    var updated_at: String? = nil
    /// False, in a project's list only: sent in one of its chats, not added to the project.
    var added: Bool? = nil

    var id: String { file_id }
    var isImage: Bool { kind == "image" }
    var isChatCopy: Bool { source == "chat_copy" }
    /// Part of its chat: it can be read from the project, not changed or removed there.
    var isFromChat: Bool { added == false }
    /// A text or Markdown file the user added, small enough to edit on the phone (as `ProjectFile.isEditableText`).
    var isEditableText: Bool {
        guard source == "upload", made_by == nil, !isFromChat, size <= 512 * 1024 else { return false }
        return mime.lowercased().hasPrefix("text/")
            || ["md", "markdown", "txt"].contains((name as NSString).pathExtension.lowercased())
    }

    init(file_id: String, name: String, mime: String = "application/octet-stream", size: Int = 0,
         kind: String = "document", source: String = "upload", created_at: String = "", made_by: String? = nil,
         added: Bool? = nil) {
        self.file_id = file_id
        self.name = name
        self.mime = mime
        self.size = size
        self.kind = kind
        self.source = source
        self.created_at = created_at
        self.made_by = made_by
        self.added = added
    }

    private enum Key: String, CodingKey {
        case file_id, name, mime, size, kind, source, created_at, made_by, updated_at, added
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        file_id = try c.decode(String.self, forKey: .file_id)
        name = try c.decode(String.self, forKey: .name)
        mime = try c.decodeIfPresent(String.self, forKey: .mime) ?? "application/octet-stream"
        size = try c.decodeIfPresent(Int.self, forKey: .size) ?? 0
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "document"
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? "upload"
        created_at = try c.decodeIfPresent(String.self, forKey: .created_at) ?? ""
        made_by = try c.decodeIfPresent(String.self, forKey: .made_by)
        updated_at = try c.decodeIfPresent(String.self, forKey: .updated_at)
        added = try c.decodeIfPresent(Bool.self, forKey: .added)
    }
}

// MARK: - Messages

/// A voice memo's recording, kept with its chat. It is not one of the chat's files: only its bubble asks for it.
struct PrivateVoiceNote: Codable, Equatable, Hashable, Sendable, PrivateValue {
    let file_id: String
    let duration: Double
    let waveform: [Double]

    var details: VoiceDetails { VoiceDetails(duration: duration, waveform: waveform) }
}

struct PrivateMessage: Codable, Equatable, Hashable, Identifiable, Sendable, PrivateValue {
    /// A notice can share its question's `seq`, so a row is both.
    struct ID: Hashable, Sendable {
        let seq: Int
        let role: String
    }

    let seq: Int
    let chat_id: String
    let profile_id: String
    /// user | assistant | notice
    let role: String
    let text: String
    let at: String
    var client_id: String? = nil
    /// A reply's (or notice's) question.
    var reply_to: Int? = nil
    var files: [PrivateFile]? = nil
    /// interrupted | failed | stopped: show `text` as a system line.
    var notice: String? = nil
    /// Why it failed.
    var code: String? = nil
    /// The draft this reply replaces.
    var draft_id: String? = nil
    /// Said as a voice memo: `text` is its words.
    var voice: PrivateVoiceNote? = nil

    var id: ID { ID(seq: seq, role: role) }
    var isUser: Bool { role == "user" }
    var isNotice: Bool { role == "notice" }
    var date: Date? { PrivateDate.parse(at) }

    /// Replies sit under their questions, also when the next question was saved first.
    fileprivate var order: (Int, Int, Int) { (isUser ? seq : reply_to ?? seq, isUser ? 0 : 1, seq) }
}

/// The reply as it's being written: the whole of it so far.
struct PrivateDraft: Codable, Equatable, Hashable, Sendable, PrivateValue {
    let draft_id: String
    var text: String
}

/// A message the instance hasn't confirmed yet. Show it after the saved ones.
struct PrivateOutgoing: Equatable, Identifiable, Sendable, PrivateValue {
    let client_id: String
    let text: String
    let files: [PrivateFile]
    let at: Date
    /// Nil while it's on its way; else why it didn't arrive (`PrivateClient.retry` or `.discard`).
    var failure: String? = nil

    var id: String { client_id }
}

/// One open chat.
struct PrivateThread: Equatable, Sendable, PrivateValue {
    /// Oldest first, as they're shown.
    var messages: [PrivateMessage] = []
    var pending: [PrivateOutgoing] = []
    var draft: PrivateDraft? = nil
    var working = false
    /// As the history said: `PrivateChat.agent_deleted`.
    var agentDeleted = false
    /// There are earlier messages (`PrivateClient.loadEarlier`).
    var more = false
    /// The history has been read.
    var loaded = false

    /// Adds a saved message in its place, or replaces the one it is.
    mutating func put(_ message: PrivateMessage) {
        if let index = messages.firstIndex(where: { $0.id == message.id }) {
            messages[index] = message
        } else {
            let index = messages.firstIndex { $0.order > message.order } ?? messages.endIndex
            messages.insert(message, at: index)
        }
        if let sent = message.client_id { pending.removeAll { $0.client_id == sent } }
    }
}

// MARK: - Answers

/// `private.list`.
struct PrivateOverview: Codable, Equatable, Sendable, PrivateValue {
    var projects: [PrivateProject]
    var chats: [PrivateChat]
    /// What private agents can do: `talk`, `lookup`.
    var capabilities: [String]
}

/// `private.project.get`.
struct PrivateProjectDetail: Codable, Equatable, Sendable, PrivateValue {
    var project: PrivateProject
    var chats: [PrivateChat]
    /// The project's own files, oldest first.
    var files: [PrivateFile]
}

/// `private.history`.
struct PrivateHistoryPage: Codable, Equatable, Sendable, PrivateValue {
    let chat_id: String
    let messages: [PrivateMessage]
    let more: Bool
    let working: Bool
    var draft: PrivateDraft? = nil
    var agent_deleted: Bool? = nil
}

/// `private.agent`: what a private chat with this agent can do.
struct PrivateAgentInfo: Codable, Equatable, Sendable {
    let profile_id: String
    let available: Bool
    /// "" when fine.
    let reason: String
    let lookup: Bool
    let lookup_reason: String
    let memory_readable: Bool
    /// Plain words on what a private chat can't recall, "" when nothing is lost.
    let memory_note: String
}
