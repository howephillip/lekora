import Combine
import Foundation
import Security
#if canImport(UIKit)
import UIKit
#endif

// The phone's side of Private (docs/private-chats-wire.md). Everything is held here in memory and nowhere else:
// no file, cache, log, UserDefaults entry or draft. Locking (or losing the connection) throws all of it away, and
// an answer or a push that arrives afterwards is dropped.

/// How `private.*` requests leave the phone. `GatewayClient` plugs in here; pushes and disconnects come back
/// through `PrivateClient.receive(_:)` and `connectionLost()`.
@MainActor
protocol PrivateTransport: AnyObject {
    /// The Hermes instance requests go to; nil when there's none. This iPhone's key is kept under it.
    var instanceId: String? { get }
    /// Where this iPhone's keys for private chats are kept.
    var phoneKeys: any PrivatePhoneKeyStore { get }
    /// One request, answered with the reply's `data`. A refusal or a lost connection is thrown as `PrivateError`.
    /// It must be sent now or not at all: nothing queued, repeated, cached or logged.
    func sendPrivate<T: Codable, R: Codable>(type: String, data: T, reply: R.Type, timeout: Double) async throws -> R
}

// MARK: - This iPhone's key

// What opens private chats besides the PIN: 32 random bytes, made on an iPhone and kept in iCloud Keychain, one per
// Hermes instance. It goes with the PIN requests and nowhere else: never into UserDefaults, a log or a cache.
// Forgetting or unpairing a computer leaves it where it is: a new phone, or pairing again, still needs it.
//
// A new one is first kept as "pending", on this iPhone only, and moves to iCloud Keychain once the instance has
// taken it. So a reply that never arrives, or two iPhones setting up at once, can't lose the real key or write over it.

protocol PrivatePhoneKeyStore: AnyObject {
    /// The one the instance has taken, as iCloud Keychain carries it. nil: there is none. Throws when the Keychain
    /// can't be read, which is not the same.
    func key(for instanceId: String) throws -> String?
    /// Saves it, over any there was.
    func save(_ key: String, for instanceId: String) throws
    /// One sent from this iPhone, not yet known to have been taken.
    func pending(for instanceId: String) throws -> String?
    /// Saves it, on this iPhone only. nil forgets it.
    func savePending(_ key: String?, for instanceId: String) throws
}

enum PrivatePhoneKey {
    /// A new one, in standard base64.
    static func make() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw PrivateError.phoneKeyNotSaved
        }
        return Data(bytes).base64EncodedString()
    }
}

/// The real store. Its own service, so nothing that clears Lekora's pairing details touches it, and its own access
/// group (Lekora.entitlements), which stays the same if the app is renamed.
final class KeychainPrivatePhoneKeys: PrivatePhoneKeyStore {
    /// From Info.plist, where the build puts the team's prefix in front.
    static let appGroup = Bundle.main.object(forInfoDictionaryKey: "LKPrivateKeyGroup") as? String

    private let service: String
    private let group: String?

    init(service: String = "com.lekora.app.private-phone-key", group: String? = KeychainPrivatePhoneKeys.appGroup) {
        self.service = service
        self.group = group
    }

    private func item(_ instanceId: String, pending: Bool) -> [String: Any] {
        var item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: pending ? service + ".pending" : service,
            kSecAttrAccount as String: instanceId,
            kSecAttrSynchronizable as String: !pending]
        if let group { item[kSecAttrAccessGroup as String] = group }
        return item
    }

    func key(for instanceId: String) throws -> String? { try read(item(instanceId, pending: false)) }

    func pending(for instanceId: String) throws -> String? { try read(item(instanceId, pending: true)) }

    func save(_ key: String, for instanceId: String) throws {
        try write(key, item(instanceId, pending: false), accessible: kSecAttrAccessibleWhenUnlocked)
    }

    func savePending(_ key: String?, for instanceId: String) throws {
        let item = item(instanceId, pending: true)
        guard let key else {
            let status = SecItemDelete(item as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw KeychainError.unexpectedStatus(status)
            }
            return
        }
        try write(key, item, accessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly)
    }

    private func read(_ item: [String: Any]) throws -> String? {
        var query = item
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = found as? Data, let key = String(data: data, encoding: .utf8) else {
            throw KeychainError.unexpectedStatus(status)
        }
        return key
    }

    private func write(_ key: String, _ item: [String: Any], accessible: CFString) throws {
        let values: [String: Any] = [kSecValueData as String: Data(key.utf8),
                                     kSecAttrAccessible as String: accessible]
        var status = SecItemUpdate(item as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(item.merging(values) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
    }
}

/// For tests and previews.
final class InMemoryPrivatePhoneKeys: PrivatePhoneKeyStore {
    var keys: [String: String]
    var pendingKeys: [String: String]

    init(_ keys: [String: String] = [:], pending: [String: String] = [:]) {
        self.keys = keys
        pendingKeys = pending
    }

    func key(for instanceId: String) throws -> String? { keys[instanceId] }
    func save(_ key: String, for instanceId: String) throws { keys[instanceId] = key }
    func pending(for instanceId: String) throws -> String? { pendingKeys[instanceId] }
    func savePending(_ key: String?, for instanceId: String) throws { pendingKeys[instanceId] = key }
}

extension PrivateError {
    static let noPhoneKey = PrivateError(
        code: "PRIVATE_PHONE_KEY",
        reason: "This iPhone doesn’t have the key for your private chats. Turn on iCloud Keychain, or use the iPhone that made them.")
    // Not PRIVATE_PHONE_KEY, which means there is no key: these are worth trying again.
    static let phoneKeyUnreadable = PrivateError(
        code: "PHONE_KEY_STORE", reason: "This iPhone couldn’t read the key for your private chats. Try again.")
    static let phoneKeyNotSaved = PrivateError(
        code: "PHONE_KEY_STORE", reason: "This iPhone couldn’t save the key for your private chats. Try again.")
}

// MARK: - The client

@MainActor
final class PrivateClient: ObservableObject {
    nonisolated static let maxFileBytes = 50 * 1024 * 1024
    /// In `capabilities` when the instance keeps voice memos' recordings. An older one is sent only the words.
    static let memoCapability = "memos"
    /// File bytes kept in memory while unlocked, so a picture isn't fetched again for every look.
    static let maxKeptBytes = 100 * 1024 * 1024

    /// `private.status`; nil until asked (`refreshPinState`).
    @Published private(set) var pinState: PrivatePinState?
    @Published private(set) var unlocked = false
    /// The list has been read since unlocking.
    @Published private(set) var loaded = false
    /// The one changed last first.
    @Published private(set) var projects: [PrivateProject] = []
    /// Of every private project, the one changed last first.
    @Published private(set) var chats: [PrivateChat] = []
    @Published private(set) var capabilities: [String] = []
    /// Open chats, by chat id (`thread(_:)`).
    @Published private(set) var threads: [String: PrivateThread] = [:]
    /// A project's own files, by project id, once `openProject` has read them.
    @Published private(set) var projectFiles: [String: [PrivateFile]] = [:]
    /// By profile id, once `agent(_:)` has asked.
    @Published private(set) var agents: [String: PrivateAgentInfo] = [:]
    /// Voice memos on their way from here, by client id (PrivateVoice.swift). One the instance couldn't keep
    /// stays until Private locks, to be played from this phone.
    @Published private(set) var memos: [String: PrivateMemo] = [:]
    /// The chats whose replies are read aloud. Kept through a lock, so coming back finds them as they were;
    /// never written down, so closing Lekora turns them off.
    @Published var spokenChats: Set<String> = []

    /// A reply or notice pushed just now (never one read from history), for voice to read aloud.
    let arrivals = PassthroughSubject<PrivateMessage, Never>()

    /// Reading the lists again after `private.changed`.
    private(set) var refreshing: Task<Void, Never>?

    fileprivate let transport: any PrivateTransport
    /// Work a private agent does later or on a schedule (docs/private.md, `private.job.*`).
    private(set) lazy var jobs = PrivateJobModel(transport: transport, client: self)
    /// Files on their way into a private project (PrivateUploads.swift).
    private(set) lazy var uploads = PrivateUploads(client: self)
    /// The confirm cards and live calls of private chats (docs/private-calls.md).
    private(set) lazy var calls = PrivateCallModel(transport: LockWatchingTransport(self)) { [weak self] chatId in
        Task { if self?.threads[chatId] != nil { try? await self?.open(chatId) } }
    }
    /// Goes up at every lock: an answer from before it is thrown away.
    fileprivate private(set) var generation = 0
    private var unlocking = 0
    private var refreshAgain = false
    private var staleProjects: Set<String> = []
    /// Chats made here that the instance hasn't heard a message of yet, and their project.
    private var newChats: [String: String] = [:]
    /// Deleted from this phone: an older answer mustn't bring it back.
    private var removed: Set<String> = []
    /// Made or changed here while the list was being read: an older answer mustn't take it away.
    private var touched: Set<String> = []
    /// How often each chat has been pushed to, to tell an older history answer from what's there now.
    private var pushed: [String: Int] = [:]
    private var finishedDrafts: Set<String> = []
    private var keptBytes: [String: Data] = [:]
    private var keptOrder: [String] = []

    private let center: NotificationCenter
    private var leaving: NSObjectProtocol?

    init(transport: any PrivateTransport, center: NotificationCenter = .default) {
        self.transport = transport
        self.center = center
        #if os(iOS)
        // Locks by itself when Lekora is left, whether or not a Private screen is there to see it.
        leaving = center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil,
                                     queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.lock() }
        }
        #endif
    }

    deinit {
        if let leaving { center.removeObserver(leaving) }
    }

    // MARK: - Looking things up

    func project(_ id: String) -> PrivateProject? { projects.first { $0.project_id == id } }
    func chat(_ id: String) -> PrivateChat? { chats.first { $0.chat_id == id } }
    func chats(in projectId: String) -> [PrivateChat] { chats.filter { $0.project_id == projectId } }
    func thread(_ chatId: String) -> PrivateThread { threads[chatId] ?? PrivateThread() }
    /// Made here, with nothing said in it yet. A chat that's neither this nor `chat(_:)` is gone.
    func isNew(_ chatId: String) -> Bool { newChats[chatId] != nil }
    /// Its agent has been deleted: it can only be read, renamed and deleted.
    func agentDeleted(_ chatId: String) -> Bool { chat(chatId)?.agent_deleted == true || thread(chatId).agentDeleted }
    func projectId(of chatId: String) -> String? { newChats[chatId] ?? chat(chatId)?.project_id }

    static func profileId(of chatId: String) -> String {
        chatId.range(of: ".p-", options: .backwards).map { String(chatId[..<$0.lowerBound]) } ?? chatId
    }

    /// An id for a new chat in the project. The instance makes the chat with its first message or file.
    func newChat(in projectId: String, with profileId: String) -> String {
        let id = "\(profileId).p-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())"
        newChats[id] = projectId
        return id
    }

    /// Takes a new chat with nothing said in it up again after a lock, which forgets every one.
    func resumeNewChat(_ id: String, in projectId: String) {
        if unlocked, chat(id) == nil { newChats[id] = projectId }
    }

    /// Holds a voice memo being sent: its recording goes with its message (`send`), under the same id.
    func keep(_ memo: PrivateMemo, for clientId: String) {
        if unlocked { memos[clientId] = memo }
    }

    // MARK: - PIN and lock

    @discardableResult
    func refreshPinState() async throws -> PrivatePinState {
        let started = generation
        let state = try await ask("private.status", EmptyData(), PrivatePinState.self)
        guard started == generation else { throw PrivateError.locked }
        if unlocked && !state.unlocked { wipe() }
        pinState = state
        return state
    }

    /// The first PIN. Unlocks. Makes this iPhone's key if it has none.
    func setPin(_ pin: String) async throws {
        let id = try instance()
        let keys = transport.phoneKeys
        let kept = try stored(id)
        let key = try kept.synced ?? keepPending(kept.pending, for: id)
        try await opening("private.pin.set", Wire.Pin(pin: pin, phone_key: key)) { Self.taken(key, for: id, in: keys) }
    }

    /// Wrong: throws `PIN_WRONG` or `PIN_WAIT` with `triesLeft` and `waitSeconds`.
    func unlock(_ pin: String) async throws {
        try await withPhoneKey { key, taken in
            try await self.opening("private.unlock", Wire.Pin(pin: pin, phone_key: key), taken: taken)
        }
    }

    func changePin(from old: String, to new: String) async throws {
        try await withPhoneKey { key, taken in
            try await self.opening("private.pin.change", Wire.PinChange(old: old, new: new, phone_key: key),
                                   taken: taken)
        }
    }

    /// A forgotten PIN, on a phone that was just paired (`pinState.can_reset`). **Erases every private project,
    /// chat and file, for good:** ask first. Unlocks. A new key (or the one still pending, which the instance may
    /// already have), which replaces the old one once the instance has taken it.
    func resetPinErasingEverything(to new: String) async throws {
        let id = try instance()
        let keys = transport.phoneKeys
        let key = try keepPending(try stored(id).pending, for: id)
        try await opening("private.pin.reset", Wire.PinReset(new: new, erase: true, phone_key: key)) {
            Self.taken(key, for: id, in: keys)
        }
        pinState?.can_reset = false
    }

    private func instance() throws -> String {
        guard let id = transport.instanceId else { throw PrivateError.disconnected }
        return id
    }

    /// The keys this iPhone has for the instance. Unreadable isn't "none": a new one must not go over it.
    private func stored(_ id: String) throws -> (synced: String?, pending: String?) {
        do {
            return (try transport.phoneKeys.key(for: id), try transport.phoneKeys.pending(for: id))
        } catch {
            throw PrivateError.phoneKeyUnreadable
        }
    }

    /// The pending key, or a new one, kept before the instance hears of it.
    private func keepPending(_ pending: String?, for id: String) throws -> String {
        if let pending { return pending }
        let made = try PrivatePhoneKey.make()
        do { try transport.phoneKeys.savePending(made, for: id) } catch { throw PrivateError.phoneKeyNotSaved }
        return made
    }

    /// The instance has taken `key`: it goes where iCloud Keychain carries it, and nothing is pending. If that
    /// can't be saved it stays pending, and is moved the next time it works.
    private static func taken(_ key: String, for id: String, in keys: any PrivatePhoneKeyStore) {
        do {
            if (try? keys.key(for: id)) != key { try keys.save(key, for: id) }
            try keys.savePending(nil, for: id)
        } catch {}
    }

    /// Asks with the key the instance has taken, then, if that's refused, with one still pending (its answer may
    /// never have arrived). The instance looks at the key before the PIN, so a wrong one costs no try.
    private func withPhoneKey(
        _ ask: @MainActor (_ key: String, _ taken: @MainActor () -> Void) async throws -> Void
    ) async throws {
        let id = try instance()
        let keys = transport.phoneKeys
        let kept = try stored(id)
        var candidates = [kept.synced, kept.pending].compactMap { $0 }
        guard !candidates.isEmpty else { throw PrivateError.noPhoneKey }
        if candidates.count == 2, candidates[0] == candidates[1] { candidates.removeLast() }
        let started = generation
        for (index, key) in candidates.enumerated() {
            // Locked since the first was asked: nothing more is sent.
            guard started == generation else { throw PrivateError.locked }
            do {
                return try await ask(key) { Self.taken(key, for: id, in: keys) }
            } catch let error as PrivateError
                        where error.code == PrivateError.noPhoneKey.code && index < candidates.count - 1 {}
        }
    }

    /// Forgets everything private at once, whether or not the instance can be told. Call it when the app leaves
    /// the screen.
    @discardableResult
    func lock() -> Task<Void, Never> {
        let open = unlocked || unlocking > 0
        wipe()
        return open ? tellLock() : Task {}
    }

    /// The connection ended (or a new one began): it's locked on the instance.
    func connectionLost() {
        wipe()
    }

    /// What a PIN screen shows for `work` (`unlock`, `setPin`, …).
    func pinAnswer(_ work: @MainActor () async throws -> Void) async -> PrivatePinOutcome {
        do {
            try await work()
            return .ok
        } catch {
            return Self.known(error).pinOutcome
        }
    }

    // MARK: - Lists and projects

    func refresh() async throws {
        touched = []
        let before = pushed
        let list = try await call("private.list", EmptyData(), PrivateOverview.self)
        // Started or stopped replying while the list was on its way: what's here is newer than what it says.
        let working = Dictionary(chats.filter { pushed[$0.chat_id] != before[$0.chat_id] }.map { ($0.chat_id, $0.working) },
                                 uniquingKeysWith: { first, _ in first })
        let projectIds = Set(list.projects.map(\.project_id))
        let chatIds = Set(list.chats.map(\.chat_id))
        let gone = chats.map(\.chat_id).filter { !chatIds.contains($0) && !touched.contains($0) }
        let madeSince = projects.filter { touched.contains($0.project_id) && !projectIds.contains($0.project_id) }
        let saidSince = chats.filter { touched.contains($0.chat_id) && !chatIds.contains($0.chat_id) }
        projects = (madeSince + list.projects).filter { !removed.contains($0.project_id) }
        chats = (saidSince + list.chats).filter { !removed.contains($0.chat_id) }
        for (id, now) in working { change(chat: id) { $0.working = now } }
        capabilities = list.capabilities
        for id in gone {
            forgetChat(id)
        }
        for id in projectFiles.keys where project(id) == nil {
            projectFiles[id] = nil
        }
        for id in chatIds {
            newChats[id] = nil
        }
        loaded = true
    }

    /// The project with its chats and files (`projectFiles`).
    func openProject(_ projectId: String) async throws {
        let detail = try await call("private.project.get", Wire.Project(project_id: projectId),
                                    PrivateProjectDetail.self)
        guard !removed.contains(projectId) else { return }
        replace(detail.project)
        let ids = Set(detail.chats.map(\.chat_id))
        let others = chats.filter { $0.project_id != projectId || (touched.contains($0.chat_id) && !ids.contains($0.chat_id)) }
        let here = detail.chats.filter { !removed.contains($0.chat_id) }
        chats = (others + here).sorted { $0.updated_at > $1.updated_at }
        // A file the user wrote can be written over under its id (here or on another phone): read it again.
        let before = projectFiles[projectId] ?? []
        for file in detail.files where file.isEditableText || before.contains(where: { $0.file_id == file.file_id && $0 != file }) {
            forgetBytes(file.file_id)
        }
        projectFiles[projectId] = detail.files.filter { !removed.contains($0.file_id) }
    }

    @discardableResult
    func createProject(name: String, goal: String = "", icon: String? = nil) async throws -> PrivateProject {
        let made = try await call("private.project.create",
                                  Wire.ProjectCreate(name: name, goal: goal.isEmpty ? nil : goal, icon: icon),
                                  Wire.ProjectResult.self).project
        touched.insert(made.project_id)
        replace(made)
        projectFiles[made.project_id] = []
        return made
    }

    func updateProject(_ projectId: String, name: String? = nil, goal: String? = nil,
                       icon: String? = nil) async throws {
        let project = try await call("private.project.update",
                                     Wire.ProjectUpdate(project_id: projectId, name: name, goal: goal, icon: icon),
                                     Wire.ProjectResult.self).project
        replace(project)
    }

    /// Erases its chats and files too: ask first.
    func deleteProject(_ projectId: String) async throws {
        _ = try await call("private.project.delete", Wire.Project(project_id: projectId), EmptyData.self)
        removed.insert(projectId)
        for id in chats(in: projectId).map(\.chat_id) + newChats.filter({ $0.value == projectId }).map(\.key) {
            removed.insert(id)
            forgetChat(id)
        }
        chats.removeAll { $0.project_id == projectId }
        projects.removeAll { $0.project_id == projectId }
        for file in projectFiles.removeValue(forKey: projectId) ?? [] {
            forgetBytes(file.file_id)
        }
    }

    /// Copies an ordinary conversation (as in `chats.list`) into the project, to read. The original stays.
    @discardableResult
    func copyChat(sessionId: String, of profileId: String, into projectId: String) async throws -> PrivateFile {
        let file = try await call("private.project.chat.copy",
                                  Wire.ChatCopy(project_id: projectId, profile_id: profileId, session_id: sessionId),
                                  Wire.FileResult.self, timeout: 120).file
        added(file, to: projectId)
        return file
    }

    func removeFile(_ fileId: String, from projectId: String) async throws {
        _ = try await call("private.project.file.remove", Wire.FileInProject(project_id: projectId, file_id: fileId),
                           EmptyData.self)
        removed.insert(fileId)
        forgetBytes(fileId)
        projectFiles[projectId]?.removeAll { $0.file_id == fileId }
        change(project: projectId) { $0.files = max($0.files - 1, 0) }
    }

    /// What a private chat with this agent can do (`agents`).
    @discardableResult
    func agent(_ profileId: String) async throws -> PrivateAgentInfo {
        let info = try await call("private.agent", Wire.Profile(profile_id: profileId), PrivateAgentInfo.self)
        agents[profileId] = info
        return info
    }

    // MARK: - Chats

    /// Reads the chat's newest messages into `thread(_:)`. Call it when the chat comes on screen.
    func open(_ chatId: String) async throws {
        guard unlocked else { throw PrivateError.locked }
        guard !isNew(chatId) else { return }
        let before = pushed[chatId, default: 0]
        let page = try await call("private.history", Wire.History(chat_id: chatId), PrivateHistoryPage.self)
        guard !removed.contains(chatId) else { return }
        let old = thread(chatId)
        let ids = Set(page.messages.map(\.id))
        let first = page.messages.map(\.seq).min() ?? 0
        let extra = old.messages.filter { !ids.contains($0.id) }
        var new = old
        new.messages = page.messages
        new.more = page.more
        new.agentDeleted = page.agent_deleted == true
        // Earlier pages already read stay, unless so much was said since that there'd be a gap.
        if old.messages.contains(where: { ids.contains($0.id) }) {
            let earlier = extra.filter { $0.seq < first }
            if !earlier.isEmpty {
                new.messages = earlier + new.messages
                new.more = old.more
            }
        }
        for message in extra where message.seq >= first {
            new.put(message)
        }
        let sent = Set(new.messages.compactMap(\.client_id))
        new.pending.removeAll { sent.contains($0.client_id) }
        finishedDrafts.formUnion(page.messages.compactMap(\.draft_id))
        // What was pushed while this was on its way is newer than what it says.
        if pushed[chatId, default: 0] == before {
            new.working = page.working
            new.draft = page.draft.flatMap { finishedDrafts.contains($0.draft_id) ? nil : $0 }
        }
        new.loaded = true
        threads[chatId] = new
    }

    func loadEarlier(_ chatId: String) async throws {
        let now = thread(chatId)
        guard now.loaded, now.more, let first = now.messages.map(\.seq).min() else { return }
        let page = try await call("private.history", Wire.History(chat_id: chatId, before: first),
                                  PrivateHistoryPage.self)
        guard var thread = threads[chatId] else { return }
        let ids = Set(thread.messages.map(\.id))
        thread.messages = page.messages.filter { !ids.contains($0.id) } + thread.messages
        thread.more = page.more
        threads[chatId] = thread
    }

    /// Says something in the chat. It shows in `thread(_:).pending` until the instance has saved it; if that
    /// fails it stays there with why (`retry`, `discard`). `/stop` stops the reply and says nothing.
    func send(_ chatId: String, text: String, files: [PrivateFile] = [],
              id: String = UUID().uuidString.lowercased()) async throws {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if words.lowercased() == "/stop" && files.isEmpty {
            try await stop(chatId)
            return
        }
        guard unlocked else { throw PrivateError.locked }
        guard !words.isEmpty || !files.isEmpty else { return }
        let message = PrivateOutgoing(client_id: id, text: words, files: files, at: Date())
        threads[chatId, default: PrivateThread()].pending.append(message)
        try await deliver(message, to: chatId)
    }

    /// Sends a failed message again. It keeps its id, so the agent isn't asked twice.
    func retry(_ clientId: String, in chatId: String) async throws {
        guard var thread = threads[chatId],
              let index = thread.pending.firstIndex(where: { $0.client_id == clientId && $0.failure != nil }) else { return }
        thread.pending[index].failure = nil
        threads[chatId] = thread
        try await deliver(thread.pending[index], to: chatId)
    }

    func discard(_ clientId: String, in chatId: String) {
        threads[chatId]?.pending.removeAll { $0.client_id == clientId }
        memos[clientId] = nil
    }

    func stop(_ chatId: String) async throws {
        guard unlocked else { throw PrivateError.locked }
        guard !isNew(chatId) else { return }
        _ = try await call("private.stop", Wire.Chat(chat_id: chatId), EmptyData.self)
    }

    func rename(_ chatId: String, to title: String) async throws {
        let answer = try await call("private.rename", Wire.Rename(chat_id: chatId, title: title), Wire.Rename.self)
        change(chat: chatId) { $0.title = answer.title }
    }

    /// Erases the chat and its files: ask first.
    func delete(_ chatId: String) async throws {
        guard unlocked else { throw PrivateError.locked }
        // A file may already have made it on the instance, so a "new" one is asked about too.
        do {
            _ = try await call("private.delete", Wire.Chat(chat_id: chatId), EmptyData.self)
        } catch let error as PrivateError where error.code == "UNKNOWN_CHAT" && isNew(chatId) {}
        if let projectId = chat(chatId)?.project_id {
            change(project: projectId) { $0.chats = max($0.chats - 1, 0) }
        }
        removed.insert(chatId)
        chats.removeAll { $0.chat_id == chatId }
        forgetChat(chatId)
    }

    // MARK: - Files

    /// A file to go with a message: pass what comes back to `send`. The bytes stay in memory; no copy is made.
    func upload(_ data: Data, name: String, mime: String? = nil, toChat chatId: String,
                progress: (Double) -> Void = { _ in }) async throws -> PrivateFile {
        try await upload(data, name: name, mime: mime, chatId: chatId, projectId: projectId(of: chatId),
                         progress: progress)
    }

    /// A file of the project's own. With `replacing` (one the user added), the new content takes its place under
    /// the same id.
    @discardableResult
    func upload(_ data: Data, name: String, mime: String? = nil, toProject projectId: String,
                replacing: String? = nil, progress: (Double) -> Void = { _ in }) async throws -> PrivateFile {
        let file = try await upload(data, name: name, mime: mime, chatId: nil, projectId: projectId,
                                    replacing: replacing, progress: progress)
        added(file, to: projectId)
        return file
    }

    /// The file's bytes, in memory. Don't write them anywhere.
    func data(for file: PrivateFile) async throws -> Data {
        guard unlocked else { throw PrivateError.locked }
        if let kept = keptBytes[file.file_id] { return kept }
        var data = Data()
        while true {
            try Task.checkCancellation()
            let part = try await call("private.file.read", Wire.FileRead(file_id: file.file_id, offset: data.count),
                                      Wire.FilePart.self, timeout: 90)
            guard part.offset == data.count, let bytes = Data(base64Encoded: part.data),
                  part.done || !bytes.isEmpty, data.count + bytes.count <= Self.maxFileBytes else {
                throw PrivateError.badAnswer
            }
            data.append(bytes)
            if part.done { break }
        }
        keep(data, file.file_id)
        return data
    }

    /// A voice memo's recording, if it's in memory already.
    func keptRecording(_ note: PrivateVoiceNote) -> Data? { keptBytes[note.file_id] }

    /// A voice memo's recording, to play. In memory, as every private file.
    func recording(_ note: PrivateVoiceNote) async throws -> Data {
        try await data(for: PrivateFile(file_id: note.file_id, name: ""))
    }

    // MARK: - Pushes

    /// A `private.*` push: the whole frame, as it came.
    func receive(_ frame: Data) {
        guard let type = (try? JSONDecoder().decode(Wire.Head.self, from: frame))?.type else { return }
        if type == "private.locked" {
            wipe()
            return
        }
        guard unlocked else { return }
        jobs.receive(frame)
        switch type {
        case "private.card", "private.call.changed":
            calls.receive(frame)
            readAgain()  // the lists say what's waiting for you
        case "private.message":
            if let push: Wire.MessagePush = Self.body(frame) { arrived(push.message) }
        case "private.draft":
            guard let push: Wire.DraftPush = Self.body(frame), !removed.contains(push.chat_id),
                  !finishedDrafts.contains(push.draft_id) else { return }
            pushed[push.chat_id, default: 0] += 1
            threads[push.chat_id, default: PrivateThread()].draft = PrivateDraft(draft_id: push.draft_id, text: push.text)
            setWorking(true, push.chat_id)
        case "private.typing":
            guard let push: Wire.TypingPush = Self.body(frame), !removed.contains(push.chat_id) else { return }
            pushed[push.chat_id, default: 0] += 1
            setWorking(push.active, push.chat_id)
        case "private.changed":
            let push: Wire.ChangedPush? = Self.body(frame)
            if let id = push?.project_id, projectFiles[id] != nil { staleProjects.insert(id) }
            readAgain()
        default:
            break
        }
    }

    // MARK: - Inside

    private func arrived(_ message: PrivateMessage) {
        let id = message.chat_id
        guard !removed.contains(id) else { return }
        pushed[id, default: 0] += 1
        var thread = thread(id)
        let fresh = !message.isUser && !thread.messages.contains { $0.id == message.id }
        thread.put(message)
        defer { if fresh { arrivals.send(message) } }
        if message.isUser {
            thread.working = true
        } else if message.reply_to != nil {
            // A job's or a call's result answers no question: a reply being written stays as it is.
            if let draft = message.draft_id { finishedDrafts.insert(draft) }
            if let draft = thread.draft { finishedDrafts.insert(draft.draft_id) }
            thread.draft = nil
            thread.working = Self.waiting(thread, after: message.reply_to ?? message.seq)
        }
        threads[id] = thread
        // Another phone started it: the list says which project it's in.
        guard chat(id) != nil else {
            readAgain()
            return
        }
        said(message, working: thread.working)
    }

    /// A later question has no reply yet.
    private static func waiting(_ thread: PrivateThread, after seq: Int) -> Bool {
        let answered = Set(thread.messages.compactMap { $0.isUser ? nil : $0.reply_to })
        return thread.messages.contains { $0.isUser && $0.seq > seq && !answered.contains($0.seq) }
    }

    /// The chat's line in the lists, after something was said in it.
    private func said(_ message: PrivateMessage, working: Bool) {
        guard let index = chats.firstIndex(where: { $0.chat_id == message.chat_id }) else { return }
        var chat = chats[index]
        chat.working = working
        touched.insert(chat.chat_id)
        if message.isNotice {
            chats[index] = chat
            return
        }
        if !message.text.isEmpty { chat.preview = String(message.text.prefix(160)) }
        chat.updated_at = message.at
        chats.remove(at: index)
        chats.insert(chat, at: 0)
    }

    private func deliver(_ message: PrivateOutgoing, to chatId: String) async throws {
        do {
            // The recording first, so it's saved together with its words. Sent again, it goes up again; the
            // instance keeps one, by the message's id.
            var voice: Wire.Voice?
            if let memo = memos[message.client_id], capabilities.contains(Self.memoCapability) {
                let upload = try await sendRecording(memo.wav(), for: message.client_id, in: chatId)
                voice = Wire.Voice(upload_id: upload, duration: memo.duration, waveform: memo.waveform)
            }
            let answer = try await call("private.send", Wire.Send(
                chat_id: chatId, client_id: message.client_id, text: message.text, project_id: projectId(of: chatId),
                files: message.files.isEmpty ? nil : message.files.map(\.file_id), voice: voice),
                Wire.Sent.self, timeout: 60)
            saved(answer.message, clientId: message.client_id)
        } catch let error as PrivateError {
            if let index = threads[chatId]?.pending.firstIndex(where: { $0.client_id == message.client_id }) {
                // Refused for what it says: sending it again can't help.
                if error.code == "NOT_SUPPORTED" || error.code == "INVALID_REQUEST" {
                    threads[chatId]?.pending.remove(at: index)
                } else {
                    threads[chatId]?.pending[index].failure = error.reason
                }
            }
            throw error
        }
    }

    /// The instance has this phone's message.
    private func saved(_ message: PrivateMessage, clientId: String) {
        let id = message.chat_id
        guard !removed.contains(id) else { return }
        var thread = thread(id)
        thread.put(message)
        thread.pending.removeAll { $0.client_id == clientId }
        // The instance has the recording now: it's held like a file that was read.
        if let voice = message.voice, let memo = memos.removeValue(forKey: clientId) {
            keep(memo.wav(), voice.file_id)
        }
        // The reply can be here already, when it was quick or this was sent a second time.
        if !thread.messages.contains(where: { !$0.isUser && $0.reply_to == message.seq }) {
            thread.working = true
        }
        if let projectId = newChats.removeValue(forKey: id) {
            thread.loaded = true
            if chat(id) == nil {
                let words = message.text.isEmpty ? message.files?.first?.name ?? "" : message.text
                chats.insert(PrivateChat(chat_id: id, profile_id: message.profile_id, project_id: projectId,
                                         title: String(words.prefix(100)), created_at: message.at,
                                         updated_at: message.at), at: 0)
                change(project: projectId) { $0.chats += 1 }
            }
        }
        threads[id] = thread
        said(message, working: thread.working)
    }

    private func setWorking(_ working: Bool, _ chatId: String) {
        threads[chatId, default: PrivateThread()].working = working
        change(chat: chatId) { $0.working = working }
    }

    private func upload(_ data: Data, name: String, mime: String?, chatId: String?, projectId: String?,
                        replacing: String? = nil, progress: (Double) -> Void) async throws -> PrivateFile {
        guard unlocked else { throw PrivateError.locked }
        guard data.count <= Self.maxFileBytes else { throw PrivateError.tooLarge }
        let begun = try await call("private.file.begin", Wire.FileBegin(
            chat_id: chatId, project_id: projectId, name: name, mime: mime, size: data.count, replaces: replacing),
            Wire.Begun.self)
        try await sendPieces(data, of: begun, progress: progress)
        let file = try await call("private.file.end", Wire.Upload(upload_id: begun.upload_id),
                                  Wire.FileResult.self, timeout: 60).file
        progress(1)
        keep(data, file.file_id)
        return file
    }

    /// A voice memo's recording: uploaded like a file but never ended, so it can't become one. Its message
    /// (`private.send`) takes it by the id returned here.
    private func sendRecording(_ data: Data, for clientId: String, in chatId: String) async throws -> String {
        guard data.count <= Self.maxFileBytes else { throw PrivateError.tooLarge }
        let begun = try await call("private.file.begin", Wire.FileBegin(
            chat_id: chatId, project_id: projectId(of: chatId), name: "Voice memo.wav", mime: "audio/wav",
            size: data.count, voice_for: clientId), Wire.Begun.self)
        try await sendPieces(data, of: begun) { _ in }
        return begun.upload_id
    }

    private func sendPieces(_ data: Data, of begun: Wire.Begun, progress: (Double) -> Void) async throws {
        var offset = 0
        progress(0)
        while offset < data.count {
            try Task.checkCancellation()
            let start = data.startIndex + offset
            let chunk = data.subdata(in: start..<min(start + max(begun.chunk_size, 1), data.endIndex))
            let answer = try await call("private.file.chunk", Wire.FileChunk(
                upload_id: begun.upload_id, offset: offset, data: chunk.base64EncodedString()),
                Wire.Received.self, timeout: 90)
            guard answer.received > offset, answer.received <= data.count else { throw PrivateError.badAnswer }
            offset = answer.received
            progress(Double(offset) / Double(data.count))
        }
    }

    private func added(_ file: PrivateFile, to projectId: String) {
        if let index = projectFiles[projectId]?.firstIndex(where: { $0.file_id == file.file_id }) {
            projectFiles[projectId]?[index] = file
            return
        }
        projectFiles[projectId]?.append(file)
        change(project: projectId) { $0.files += 1 }
    }

    private func replace(_ project: PrivateProject) {
        guard !removed.contains(project.project_id) else { return }
        if let index = projects.firstIndex(where: { $0.project_id == project.project_id }) {
            projects[index] = project
        } else {
            projects.insert(project, at: 0)
        }
    }

    private func change(project id: String, _ edit: (inout PrivateProject) -> Void) {
        if let index = projects.firstIndex(where: { $0.project_id == id }) { edit(&projects[index]) }
    }

    private func change(chat id: String, _ edit: (inout PrivateChat) -> Void) {
        if let index = chats.firstIndex(where: { $0.chat_id == id }) { edit(&chats[index]) }
    }

    private func forgetChat(_ chatId: String) {
        let thread = threads.removeValue(forKey: chatId)
        for file in thread?.messages.flatMap({ $0.files ?? [] }) ?? [] {
            forgetBytes(file.file_id)
        }
        for voice in thread?.messages.compactMap(\.voice) ?? [] {
            forgetBytes(voice.file_id)
        }
        newChats[chatId] = nil
        pushed[chatId] = nil
    }

    private func keep(_ data: Data, _ fileId: String) {
        forgetBytes(fileId)
        keptBytes[fileId] = data
        keptOrder.append(fileId)
        var total = keptBytes.values.reduce(0) { $0 + $1.count }
        while total > Self.maxKeptBytes, keptOrder.count > 1 {
            total -= keptBytes.removeValue(forKey: keptOrder.removeFirst())?.count ?? 0
        }
    }

    private func forgetBytes(_ fileId: String) {
        keptBytes[fileId] = nil
        keptOrder.removeAll { $0 == fileId }
    }

    /// `private.changed`: the lists again, and again if it changes while they're being read.
    private func readAgain() {
        refreshAgain = true
        guard refreshing == nil else { return }
        let started = generation
        refreshing = Task { [weak self] in
            while let self, self.generation == started, self.refreshAgain {
                self.refreshAgain = false
                try? await self.refresh()
                let projects = self.staleProjects
                self.staleProjects = []
                for id in projects where self.generation == started {
                    try? await self.openProject(id)
                }
            }
            if let self, self.generation == started { self.refreshing = nil }
        }
    }

    private func wipe() {
        calls.wipe()
        generation += 1
        unlocked = false
        loaded = false
        projects = []
        chats = []
        capabilities = []
        threads = [:]
        projectFiles = [:]
        agents = [:]
        memos = [:]
        newChats = [:]
        removed = []
        touched = []
        pushed = [:]
        finishedDrafts = []
        keptBytes = [:]
        keptOrder = []
        staleProjects = []
        refreshAgain = false
        refreshing?.cancel()
        refreshing = nil
        pinState?.unlocked = false
    }

    private func tellLock() -> Task<Void, Never> {
        Task { [transport] in
            _ = try? await transport.sendPrivate(type: "private.lock", data: EmptyData(), reply: EmptyData.self,
                                                 timeout: 30)
        }
    }

    /// The PIN requests that leave the connection unlocked.
    private func opening<T: Codable>(_ type: String, _ data: T, taken: @MainActor () -> Void) async throws {
        let started = generation
        unlocking += 1
        defer { unlocking -= 1 }
        do {
            _ = try await ask(type, data, EmptyData.self)
        } catch let error as PrivateError where error.code == "TIMEOUT" {
            _ = tellLock()  // it may still unlock there
            throw error
        }
        // The instance has it, even if this phone has locked meanwhile.
        taken()
        // Locked while it was being checked: the instance has unlocked, so lock it again.
        guard started == generation else {
            _ = tellLock()
            throw PrivateError.locked
        }
        unlocked = true
        pinState?.pin_set = true
        pinState?.unlocked = true
    }

    /// A request that needs Private unlocked. Its answer is dropped if it has locked since.
    private func call<T: Codable, R: Codable>(_ type: String, _ data: T, _ reply: R.Type,
                                              timeout: Double = 30) async throws -> R {
        guard unlocked else { throw PrivateError.locked }
        let started = generation
        do {
            let answer = try await ask(type, data, reply, timeout: timeout)
            guard started == generation else { throw PrivateError.locked }
            return answer
        } catch let error as PrivateError {
            guard started == generation else { throw PrivateError.locked }
            if error.code == PrivateError.locked.code { wipe() }
            throw error
        }
    }

    private func ask<T: Codable, R: Codable>(_ type: String, _ data: T, _ reply: R.Type,
                                              timeout: Double = 30) async throws -> R {
        do {
            return try await transport.sendPrivate(type: type, data: data, reply: reply, timeout: timeout)
        } catch {
            throw Self.known(error)
        }
    }

    /// Never the error's own description: a decoding error can quote what it read.
    private static func known(_ error: Error) -> PrivateError {
        if let error = error as? PrivateError { return error }
        if error is DecodingError { return .badAnswer }
        return PrivateError(code: "CLIENT", reason: "Something went wrong. Try again.")
    }

    private static func body<D: Codable>(_ frame: Data) -> D? {
        (try? JSONDecoder().decode(Wire.Frame<D>.self, from: frame))?.data
    }
}

extension PrivateError {
    var pinOutcome: PrivatePinOutcome {
        if let waitSeconds, waitSeconds > 0 { return .wait(seconds: waitSeconds) }
        if code == "PIN_WRONG" { return .wrong(triesLeft: triesLeft ?? 0) }
        if code == PrivateError.noPhoneKey.code { return .noKey(reason) }
        return .failed(reason)
    }
}

/// For the calls model, which sends by itself: the instance saying "locked" locks the phone too. (It can say so
/// even though what was asked did happen; the next unlock shows how things stand.)
@MainActor
private final class LockWatchingTransport: PrivateTransport {
    private weak var client: PrivateClient?
    private let inner: any PrivateTransport

    init(_ client: PrivateClient) {
        self.client = client
        inner = client.transport
    }

    var instanceId: String? { inner.instanceId }
    var phoneKeys: any PrivatePhoneKeyStore { inner.phoneKeys }

    func sendPrivate<T: Codable, R: Codable>(type: String, data: T, reply: R.Type, timeout: Double) async throws -> R {
        let asked = client?.generation
        do {
            return try await inner.sendPrivate(type: type, data: data, reply: reply, timeout: timeout)
        } catch let error as PrivateError where error.code == PrivateError.locked.code {
            // An answer from before a lock says nothing about now.
            if let client, client.generation == asked { client.connectionLost() }
            throw error
        }
    }
}

/// Request, result and push shapes.
private enum Wire {
    struct Pin: Codable { let pin: String; let phone_key: String }
    struct PinChange: Codable { let old: String; let new: String; let phone_key: String }
    struct PinReset: Codable { let new: String; let erase: Bool; let phone_key: String }
    struct Profile: Codable { let profile_id: String }
    struct Project: Codable { let project_id: String }
    struct ProjectCreate: Codable { let name: String; let goal: String?; let icon: String? }
    struct ProjectUpdate: Codable {
        let project_id: String
        let name: String?
        let goal: String?
        let icon: String?
    }
    struct ProjectResult: Codable { let project: PrivateProject }
    struct ChatCopy: Codable { let project_id: String; let profile_id: String; let session_id: String }
    struct FileInProject: Codable { let project_id: String; let file_id: String }
    struct Chat: Codable { let chat_id: String }
    struct History: Codable { let chat_id: String; var before: Int? = nil; var limit: Int? = nil }
    struct Send: Codable {
        let chat_id: String
        let client_id: String
        let text: String
        let project_id: String?
        let files: [String]?
        var voice: Voice? = nil
    }
    struct Voice: Codable { let upload_id: String; let duration: Double; let waveform: [Double] }
    struct Sent: Codable { let message: PrivateMessage }
    struct Rename: Codable { let chat_id: String; let title: String }
    struct FileBegin: Codable {
        let chat_id: String?
        let project_id: String?
        let name: String
        let mime: String?
        let size: Int
        var replaces: String? = nil
        var voice_for: String? = nil
    }
    struct Begun: Codable { let upload_id: String; let chunk_size: Int }
    struct FileChunk: Codable { let upload_id: String; let offset: Int; let data: String }
    struct Received: Codable { let received: Int }
    struct Upload: Codable { let upload_id: String }
    struct FileResult: Codable { let file: PrivateFile }
    struct FileRead: Codable { let file_id: String; let offset: Int }
    struct FilePart: Codable { let offset: Int; let data: String; let done: Bool }

    struct Head: Codable { let type: String }
    struct Frame<D: Codable>: Codable { let data: D }
    struct MessagePush: Codable { let message: PrivateMessage }
    struct DraftPush: Codable { let chat_id: String; let draft_id: String; let text: String }
    struct TypingPush: Codable { let chat_id: String; let active: Bool }
    struct ChangedPush: Codable { var project_id: String? = nil }
}

/// Stands in for the instance, for tests and previews: it notes each request and gives the answer set for it.
@MainActor
final class FakePrivateTransport: PrivateTransport {
    struct Request {
        let type: String
        let data: [String: Any]
    }

    private(set) var requests: [Request] = []
    var instanceId: String? = "ins_fake"
    /// Holds a key already, as an iPhone that made its PIN does.
    var phoneKeys: any PrivatePhoneKeyStore =
        InMemoryPrivatePhoneKeys(["ins_fake": Data(repeating: 7, count: 32).base64EncodedString()])
    /// By request type: the result's `data`, from the request's. None set: `{}`. Throw `PrivateError` to refuse.
    var answers: [String: @MainActor ([String: Any]) async throws -> [String: Any]] = [:]

    var types: [String] { requests.map(\.type) }
    func last(_ type: String) -> [String: Any]? { requests.last { $0.type == type }?.data }

    func sendPrivate<T: Codable, R: Codable>(type: String, data: T, reply: R.Type, timeout: Double) async throws -> R {
        let sent = try JSONSerialization.jsonObject(with: JSONEncoder().encode(data)) as? [String: Any] ?? [:]
        requests.append(Request(type: type, data: sent))
        let answer = try await answers[type]?(sent) ?? [:]
        return try JSONDecoder().decode(R.self, from: JSONSerialization.data(withJSONObject: answer))
    }

    /// A push's frame, for `PrivateClient.receive(_:)`.
    static func push(_ type: String, _ data: [String: Any] = [:]) -> Data {
        let frame: [String: Any] = ["v": 1, "id": UUID().uuidString, "type": type, "data": data]
        return (try? JSONSerialization.data(withJSONObject: frame)) ?? Data()
    }
}
