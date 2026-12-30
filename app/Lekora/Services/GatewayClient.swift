import Foundation
import Combine

public enum GatewayConnectionState: Equatable {
    case disconnected
    case probing
    case pairing
    case connecting
    case connected(instanceName: String, profileName: String)
    case error(String)
}

/// An `error` envelope from the host, surfaced as a Swift error.
public struct HostError: Error, LocalizedError, Equatable {
    public let code: String
    public let reason: String

    public var errorDescription: String? { reason }

    /// The host no longer accepts this phone's device token (revoked, or the host's data was reset).
    public var meansCredentialsInvalid: Bool { code == "AUTH_FAILED" }
}

/// What's kept per agent, asked with any of its chats' keys too (`ChatKey`).
public struct ByAgent<Value> {
    private var values: [String: Value] = [:]

    public subscript(_ key: String) -> Value? {
        get { values[ChatKey.agent(of: key)] }
        set { values[ChatKey.agent(of: key)] = newValue }
    }
}

@MainActor
public final class GatewayClient: ObservableObject {
    @Published public private(set) var state: GatewayConnectionState = .disconnected
    @Published public private(set) var currentSeq: Int = 0
    @Published public private(set) var timeline = ChatTimeline() {
        didSet { if !onlyWriting, timeline != oldValue { cacheChanged() } }
    }
    /// More of a reply being written: it isn't kept on the phone until it's done, so there's nothing to save.
    private var onlyWriting = false
    /// Highest change number seen (docs/chat-history.md); the next `hello` asks for what
    /// changed after it.
    private var currentRev: Int = 0
    /// Each agent's read marker (highest seq read, on any of the user's phones).
    @Published public private(set) var readMarkers: [String: Int] = [:]
    /// False with hosts from before read markers: then no unread dots are shown.
    @Published public private(set) var hostTracksRead = false
    /// Each chat's Status Updates setting, "minimal" (the default) or "all" (docs/status-updates.md).
    /// Kept on the instance; the phone hides notices by it.
    @Published public private(set) var statusUpdates: [String: String] = [:]
    /// This Hermes has a vault (`hello.ack`, docs/vault.md): the side menu shows it.
    @Published public private(set) var hasVault = false
    /// Counts `vault.changed`.
    @Published private(set) var vaultChanges = 0
    /// The plugin can manage API keys (`hello.ack`, docs/keys.md).
    @Published public private(set) var hasKeys = false
    /// Counts `keys.changed`.
    @Published private(set) var keysChanges = 0
    /// The plugin can check and set up the AI model (`hello.ack.setup`, docs/setup-wizard.md).
    @Published public private(set) var hasSetup = false
    /// What `setup.status` last said of each agent, for the card in a chat whose agent has no model.
    @Published var setupAgents: [String: SetupAgent] = [:]
    /// `keysChanges` when that was asked.
    var setupAgentsAsOf = 0
    /// Setup's pages after pairing: where they are and what they know, kept here so a dropped connection doesn't
    /// lose it. (Never a key: that lives only in its field.)
    private(set) lazy var setupPages = SetupModel(gateway: self)
    /// The address typed in setup's My Own Setup, for the next pairing.
    var ownAddress: SetupOwnAddress?
    /// The code last tried, however it came (scanned, pasted, a tapped link), so Try Again can use it when
    /// nothing answered. Only in memory, and gone once it paired.
    private(set) var triedCode: String?
    /// The plugin keeps private projects (`hello.ack.private`, docs/private.md): only then is there a way in.
    @Published public private(set) var hasPrivate = false
    /// This run of Hermes, when it can be restarted from the app (`hello.ack`, docs/restart.md); else nil.
    @Published private(set) var hermesBoot: String?
    /// The run being restarted, until another one says hello.
    @Published private(set) var restartingFrom: String?
    /// It was asked to wait for what's running: "Restart Now" can still stop that.
    @Published private(set) var restartWaiting = false
    /// Gone for minutes since a restart: someone has to look at the computer.
    @Published private(set) var restartOverdue = false
    /// A change waits for a restart: asked about once, on leaving Keys.
    var restartWanted = false
    /// How long it may be gone before that's said.
    var restartPatience: TimeInterval = 180
    private var restartWatch: Task<Void, Never>?
    /// Agents whose older messages are being fetched right now.
    @Published public private(set) var loadingOlder: Set<String> = []
    /// True while the chat is on screen with the app in front: new messages count as read.
    private var chatVisible = false
    /// True while a chat is open, also with the app in the background.
    private var chatOpen = false
    @Published public private(set) var profiles: [ProfileData] = []
    /// The paired host, if any. While set, the app reconnects instead of showing the setup wizard.
    @Published public private(set) var savedHost: SavedHost?

    /// Agents currently working (profile id -> what they're doing). Cleared when the host
    /// says they've stopped, or when it goes quiet for `activityTimeout` seconds.
    @Published public private(set) var agentActivity: [String: AgentActivity] = [:]
    /// Hermes pings every ~2 s while an agent works; 3 missed pings means it's done.
    var activityTimeout: TimeInterval = 6

    /// The open chat's key (`ChatKey`: the agent for its main chat); `chat.send` goes there.
    @Published public private(set) var activeProfileId: String = "default"

    /// The host's agents that this phone uses, in the host's order.
    public var enabledProfiles: [ProfileData] {
        guard let chosen = savedHost?.enabledProfileIds else { return [] }
        return profiles.filter { chosen.contains($0.profile_id) }
    }

    public var activeProfile: ProfileData? {
        profiles.first { $0.profile_id == activeAgentId }
    }

    /// Something that happened by itself and the user should know (an open group was deleted elsewhere, an agent
    /// was switched on because none was left): shown for a few seconds over whatever is open, then cleared.
    @Published public var news: String?

    /// Choose Your Agents as filled in so far, kept here so a dropped connection doesn't lose it.
    public struct SetupDraft: Equatable, Sendable {
        public var name: String
        public var selected: Set<String>
    }
    /// Set while setup is asking; cleared once Continue has gone through.
    @Published public var setupDraft: SetupDraft?

    /// Setup's pages after pairing aren't done yet (docs/setup-wizard.md).
    public var isSettingUp: Bool { savedHost?.isSettingUp == true }

    /// They're done, or this plugin has none of them.
    func finishSetup() {
        guard var host = savedHost, host.isSettingUp else { return }
        host.setupDone = true
        try? host.saveSetupDone(to: keychain)
        savedHost = host
    }

    /// True when connected but no usable agent has been chosen yet: show "Choose Agents".
    public var needsProfileChoice: Bool {
        guard case .connected = state else { return false }
        return enabledProfiles.isEmpty
    }

    private var webSocketTask: URLSessionWebSocketTask?
    private let keychain: CredentialStore
    /// Only encrypted (`wss://`), certificate-pinned connections. Off only in tests
    /// that talk to the plain local fake host.
    private let requireTLS: Bool
    /// Makes a URLSession for a host; pinned to its certificate when a pin is given.
    private let sessionFactory: (String?) -> URLSession
    /// The session of the current connection (pinned to the host's certificate).
    private var currentSession: URLSession?
    private var heartbeatTimer: Timer?
    private var activeURL: URL?
    /// The address this connection uses (docs/tailscale.md: shown in Hermes Instances).
    @Published public private(set) var connectedVia: String?
    /// Requests awaiting a reply with the same envelope id (agent create/delete).
    private var pendingReplies: [String: CheckedContinuation<Data, Error>] = [:]
    /// Where chats are kept between launches; nil = memory only (most tests).
    private let cacheStore: ChatCacheStore?
    /// Messages still on their way, their files, and unsent text (docs/message-delivery.md).
    private let delivery: DeliveryStore
    private var cacheSaveTask: Task<Void, Never>?

    /// Which paired computer a client is for (docs/multiple-instances.md).
    public enum Start {
        /// The first paired computer (one-computer code and tests).
        case firstSaved
        /// This paired computer.
        case saved(SavedHost)
        /// None yet: for pairing a new computer.
        case fresh
    }

    public init(
        keychain: CredentialStore = KeychainManager.shared,
        requireTLS: Bool = true,
        sessionFactory: @escaping (String?) -> URLSession = { PinnedSession.make(pin: $0) },
        cacheStore: ChatCacheStore? = nil,
        start: Start = .firstSaved
    ) {
        self.keychain = keychain
        self.requireTLS = requireTLS
        self.sessionFactory = sessionFactory
        self.cacheStore = cacheStore
        self.delivery = DeliveryStore(directory: cacheStore?.directory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("lekora-outgoing-\(UUID().uuidString)", isDirectory: true))
        let saved: SavedHost?
        switch start {
        case .firstSaved: saved = SavedHost.load(from: keychain)
        case .saved(let host): saved = host
        case .fresh: saved = nil
        }
        if requireTLS, let saved, saved.certPin == nil {
            // Paired before connections were encrypted: that pairing can't be used any more.
            SavedHost.clear(instanceId: saved.instanceId, from: keychain)
            self.savedHost = nil
            self.state = .error("Lekora now encrypts the connection to \(saved.instanceName), so this iPhone needs to pair again. On your Hermes instance, run hermes lekora pair and scan the new code.")
        } else {
            self.savedHost = saved
            if let saved {
                loadCache(for: saved)
                restoreUnsent(for: saved)
                // New chats left empty: nothing of them outlasts the app.
                for key in newChats.keys where !unsentUnread && !hasContent(key) {
                    newChats[key] = nil
                    liveChats[key] = nil
                }
            }
        }
    }

    // MARK: - Cache (docs/chat-history.md)

    /// Shows the last known chats straight away, before the host answers.
    private func loadCache(for host: SavedHost) {
        guard let cache = cacheStore?.load(instanceId: host.instanceId) else { return }
        timeline = ChatTimeline(entries: cache.entries, completeProfiles: Set(cache.completeProfiles))
        currentRev = cache.rev
        currentSeq = cache.lastSeq
        readMarkers = cache.read
        hostTracksRead = cache.hostTracksRead
        statusUpdates = cache.statusUpdates ?? [:]
        profiles = cache.profiles
        groups = cache.groups ?? []
        chatsOverview = Dictionary((cache.overview ?? []).map { ($0.profile_id, $0) }, uniquingKeysWith: { a, _ in a })
        continuityAllowed = cache.continuityAllowed ?? false
        projects = cache.projects
        hasMultipleChats = cache.multipleChats ?? false
        liveChats = Dictionary((cache.liveChats ?? []).map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        newChats = cache.newChats ?? [:]
        activeProfileId = host.activeProfileId ?? cache.profiles.first?.profile_id ?? "default"
    }

    /// Saves soon (at most about once a second while things change).
    private func cacheChanged() {
        guard cacheStore != nil, cacheSaveTask == nil else { return }
        cacheSaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled, let self else { return }
            self.cacheSaveTask = nil
            self.saveCache(soon: true)
        }
    }

    /// Writes the cache now (also called when the app goes to the background).
    public func saveCacheNow() {
        saveDraftsNow()
        saveCache(soon: false)
    }

    /// `soon`: written away from the main thread, so a reply coming in doesn't make the screen hitch.
    private func saveCache(soon: Bool) {
        guard let cacheStore, let host = savedHost else { return }
        let kept = timeline.cacheSnapshot(perProfile: ChatCache.messagesPerAgent,
                                          perExtraChat: ChatCache.messagesPerExtraChat)
        let cache = ChatCache(
            instanceId: host.instanceId, rev: currentRev, lastSeq: currentSeq,
            entries: kept.entries, completeProfiles: Array(kept.completeProfiles).sorted(),
            read: readMarkers, hostTracksRead: hostTracksRead, profiles: profiles, groups: groups,
            statusUpdates: statusUpdates,
            overview: chatsOverview.values.sorted { $0.profile_id < $1.profile_id },
            continuityAllowed: continuityAllowed, projects: projects,
            multipleChats: hasMultipleChats ? true : nil,
            // Who's at work is only known while connected.
            liveChats: hasMultipleChats ? liveChats.values.map(Self.atRest).sorted { $0.key < $1.key } : nil,
            newChats: newChats.isEmpty ? nil : newChats)
        if soon { cacheStore.saveSoon(cache) } else { cacheStore.save(cache) }
    }

    /// True when a host is paired and some of its chats are known (shown while reconnecting).
    public var hasCachedChats: Bool {
        savedHost != nil && !profiles.isEmpty && !(savedHost?.enabledProfileIds ?? []).isEmpty
    }

    // MARK: - Offline (docs/auto-reconnect.md, "Offline")

    /// Set when reconnecting can't fix it: the instance's certificate changed, or it refused this
    /// phone. Anything else (the gateway restarting, no network) is just being offline for now.
    @Published public private(set) var pairingProblem = false

    /// The chats stay usable without a connection: read everything kept on the phone, write
    /// messages that go out once it's back (owner, 2026-11-15: a gateway restart threw him out).
    public var canWorkOffline: Bool { hasCachedChats && !pairingProblem }

    // MARK: - Messages on their way (docs/message-delivery.md)

    /// Everything written here that the instance hasn't confirmed, oldest first. On disk too: a message leaves it
    /// only when the instance answers with it, or the user deletes it.
    @Published public private(set) var outbox: [OutgoingMessage] = []
    /// How far a message's files are on their way (message id -> 0…1).
    @Published public private(set) var uploadProgress: [String: Double] = [:]
    /// The plugin recognises a message it already has, so one may be sent again without asking.
    private var resendSafe = false
    /// The host answers a message with its id (hosts with chat history).
    private var confirmsMessages = false
    /// Messages given to the current connection.
    private var handedNow: Set<String> = []
    /// Chats whose waiting messages are going out right now, one after the other.
    private var sendingChats: Set<String> = []
    private var isShutDown = false

    /// Catching up after `hello`: until it's done, this phone doesn't claim to have everything, and "recent"
    /// messages are held back, so the ones shown are only replaced when all the new ones are here.
    private enum CatchUp { case changes, recent }
    @Published private var catchUp: CatchUp?
    private var heldMessages: [Data] = []

    /// How often the connection is checked, and how long the answer may take.
    var heartbeatInterval: TimeInterval = 30
    var pingTimeout: TimeInterval = 20
    var uploadPingTimeout: TimeInterval = 60
    private var uploadsRunning = 0
    /// A message still unconfirmed after this long has the connection checked straight away.
    var confirmationWait: TimeInterval = 5
    private var lastHeard = Date.distantPast
    private var openChecks: Set<UUID> = []

    /// How many messages haven't reached the instance yet.
    public var queuedCount: Int { outbox.count }

    /// Added to the question before forgetting this instance; empty when nothing is waiting.
    public var forgetWarning: String {
        switch queuedCount {
        case 0: return ""
        case 1: return "\n\n1 message hasn't been sent yet. It will be deleted."
        default: return "\n\n\(queuedCount) messages haven't been sent yet. They will be deleted."
        }
    }

    /// A message of this phone's that isn't on the instance yet, as far as it knows.
    public func isOnlyHere(_ messageId: String) -> Bool { outbox.contains { $0.id == messageId } }

    /// False: it couldn't be written (no room left on the phone).
    @discardableResult
    private func saveOutbox() -> Bool {
        guard !isShutDown, let host = savedHost else { return true }
        if unsentUnread { restoreUnsent(for: host) }
        guard !unsentUnread, delivery.save(outbox, instanceId: host.instanceId) else { return false }
        if oldQueueTaken {
            UserDefaults.standard.removeObject(forKey: Self.oldQueueKey(host))
            oldQueueTaken = false
        }
        return true
    }
    /// What an earlier launch kept couldn't be read yet: nothing is written over it until it is.
    private var unsentUnread = false
    /// Messages of a version from before the outbox are in it; the old copy goes once they're written there.
    private var oldQueueTaken = false
    private static func oldQueueKey(_ host: SavedHost) -> String { "lekora.queued.\(host.instanceId)" }

    /// After a launch or a new pairing: the messages still waiting, back in their chats, and unsent text.
    private func restoreUnsent(for host: SavedHost) {
        guard let texts = delivery.drafts(instanceId: host.instanceId),
              var saved = delivery.messages(instanceId: host.instanceId) else {
            unsentUnread = true
            return
        }
        unsentUnread = false
        drafts = texts.merging(drafts) { _, typedSince in typedSince }
        // Written offline in a version from before the outbox.
        if let data = UserDefaults.standard.data(forKey: Self.oldQueueKey(host)),
           let queued = try? JSONDecoder().decode([Envelope<ChatSendData>].self, from: data) {
            oldQueueTaken = true
            for old in queued where !saved.contains(where: { $0.id == old.id }) {
                var message = OutgoingMessage(id: old.id, instanceId: host.instanceId,
                                              profileId: old.profile_id ?? activeProfileId, text: old.data.text)
                if let about = old.data.about {
                    message.about = ArtifactCard(artifact_id: about.artifact_id, title: "Artifact", kind: "text", version: 1)
                }
                message.review = old.data.review
                message.onlyByHand = Self.isTypedAnswer(old.data.text)
                saved.append(message)
            }
        }
        saved.removeAll { message in
            // Confirmed just before the app was closed.
            guard timeline.entries.contains(where: { $0.id == message.id && $0.seq != nil }) else { return false }
            delivery.deleteFiles(of: message)
            return true
        }
        for index in saved.indices {
            saved[index].handsFree = false  // that call is over: an ordinary message now
            saved[index].heard = nil
        }
        outbox = saved + outbox.filter { message in !saved.contains { $0.id == message.id } }
        showUnsent()
        saveOutbox()
    }

    /// Each one in its chat (again): after a launch, or when an agent that was missing for a while is back.
    private func showUnsent() {
        // A chat only this phone knows of so far is listed too.
        for message in outbox where hasMultipleChats && ChatKey(message.profileId).isExtra
            && liveChats[message.profileId] == nil && timeline.newestSeq(for: message.profileId) == nil {
            noteNewChat(message.profileId, projectId: message.projectId)
        }
        for message in outbox where (isListed(message.profileId) || profiles.isEmpty)
            && !timeline.entries.contains(where: { $0.id == message.id }) {
            timeline.addOutgoing(id: message.id, profileId: message.profileId, text: message.text, files: Self.shownFiles(message),
                                 voice: message.voice, about: message.about, review: message.review,
                                 date: message.createdAt, status: message.status)
        }
    }

    private static func shownFiles(_ message: OutgoingMessage) -> [ChatFile]? {
        message.files.isEmpty ? nil : message.files.map(\.shown)
    }

    /// `/approve` and the like answer whatever is waiting when they arrive.
    private static func isTypedAnswer(_ text: String) -> Bool {
        let command = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["approve", "deny", "always", "cancel"].contains { command.hasPrefix("/" + $0) || command.hasPrefix("!" + $0) }
    }

    /// A typed approval, or anything typed while the agent waits for an answer.
    private func isAnswer(_ text: String, in chat: String) -> Bool {
        Self.isTypedAnswer(text) || isAsking(in: chat)
    }

    /// A question or a "Confirm" is open: the next thing said there is taken as the answer.
    private func isAsking(in chat: String) -> Bool {
        timeline.entries.contains {
            $0.profileId == chat && ($0.card?.kind == .question || $0.card?.kind == .confirm) && $0.card?.isOpen() == true
        }
    }

    @discardableResult
    private func change(_ id: String, _ edit: (inout OutgoingMessage) -> Void) -> Bool {
        guard let index = outbox.firstIndex(where: { $0.id == id }) else { return true }
        edit(&outbox[index])
        timeline.updateOutgoing(id: id, status: outbox[index].status, files: Self.shownFiles(outbox[index]))
        return saveOutbox()
    }

    /// Kept on the phone first and shown in its chat; `sendWaiting` sends it as soon as it can be.
    private func add(_ message: OutgoingMessage) {
        var message = message
        if let project = newChats[message.profileId], !project.isEmpty { message.projectId = project }
        if var chat = liveChats[message.profileId] {
            chat.last_at = message.createdAt.timeIntervalSince1970
            if !message.text.isEmpty { chat.preview = Self.preview(message.text) }
            liveChats[message.profileId] = chat
        }
        message.onlyByHand = isAnswer(message.text, in: message.profileId)
        if message.onlyByHand, !canAnswer { Self.refuseLater(&message) }
        outbox.append(message)
        saveOutbox()
        // Saving can bring back what an earlier launch kept (`unsentUnread`), and that shows this one too.
        guard !timeline.entries.contains(where: { $0.id == message.id }) else { return }
        timeline.addOutgoing(id: message.id, profileId: message.profileId, text: message.text, files: Self.shownFiles(message),
                             voice: message.voice, about: message.about, review: message.review,
                             date: message.createdAt, status: message.status)
    }

    private static func refuseLater(_ message: inout OutgoingMessage) {
        guard !message.handedBefore else {
            message.state = .unsure  // it went out once: it may have arrived
            return
        }
        message.state = .failed
        message.reason = "an answer only goes while Lekora is connected and up to date"
    }

    /// Everything the agent asked is on screen, so an answer goes to what was read.
    private var canAnswer: Bool { openConnection != nil && catchUp == nil }

    private var openConnection: URLSessionWebSocketTask? {
        guard case .connected = state else { return nil }
        return webSocketTask
    }

    private func sendAllWaiting() {
        for chat in Set(outbox.map(\.profileId)) { Task { [weak self] in await self?.sendWaiting(in: chat) } }
    }

    /// The chat's next message to send. Nothing goes before this phone has caught up: only then is it known what
    /// arrived already, and what the agent has asked since. An agent missing from the list may be back soon.
    private func nextToSend(in chat: String) -> OutgoingMessage? {
        guard catchUp == nil, isListed(chat) else { return nil }
        return outbox.first { $0.profileId == chat && $0.state == .waiting }
    }

    private func isListed(_ chat: String) -> Bool {
        GroupData.isKey(chat) ? group(for: chat) != nil : profiles.contains { $0.profile_id == ChatKey.agent(of: chat) }
    }

    /// After this many handovers without an answer, sending it once more is the user's decision: something about
    /// it may be what breaks the connection.
    static let mostHandovers = 3
    static let mostCutUploads = 3

    /// More would make the instance close the connection, again and again.
    static let maxMessageBytes = 1_000_000

    /// Sends a chat's waiting messages in the order they were written, files first.
    private func sendWaiting(in chat: String) async {
        guard !sendingChats.contains(chat) else { return }
        sendingChats.insert(chat)
        defer { sendingChats.remove(chat) }
        while let wsTask = openConnection, let next = nextToSend(in: chat) {
            guard await uploadFiles(of: next) else { continue }
            // Still wanted, and still the same connection, after what may have been a long upload.
            guard webSocketTask === wsTask, let ready = nextToSend(in: chat), ready.id == next.id else { continue }
            // A new chat says its project with the message that makes it (none other on its way does already).
            let makesChat = newChats[chat] != nil && !outbox.contains { $0.id != ready.id && $0.profileId == chat && $0.state == .handed }
            // Asked after this was written (or it would be marked as an answer).
            if isAsking(in: chat), !ready.onlyByHand {
                fail(ready.id, reason: "a question came in first, and this would have been taken as the answer")
                continue
            }
            let envelope = Self.makeChatSendEnvelope(
                text: ready.text, instanceId: ready.instanceId, profileId: ready.profileId,
                files: ready.files.isEmpty ? nil : ready.files.compactMap { $0.uploaded?.file_id }, voice: ready.voice,
                handsFree: ready.handsFree, about: ready.about?.artifact_id, review: ready.review, heard: ready.heard,
                projectId: makesChat ? ready.projectId : nil, id: ready.id)
            guard let size = try? JSONEncoder().encode(envelope).count, size <= Self.maxMessageBytes else {
                fail(ready.id, reason: "it's too long for one message")
                continue
            }
            handedNow.insert(ready.id)
            let written = change(ready.id) {  // on disk before it leaves
                $0.state = .handed
                $0.handovers += 1
            }
            guard written || resendSafe else {
                // After a restart nothing would say it went out, and an older plugin would take it twice.
                fail(ready.id, reason: "this iPhone has no room left")
                continue
            }
            do {
                try await send(envelope, on: wsTask)
                if confirmsMessages {
                    checkConnection(ifUnconfirmed: ready.id, on: wsTask)
                } else {
                    timeline.updateOutgoing(id: ready.id, status: .sent, files: Self.shownFiles(ready))
                    confirm(ready.id)  // a host from before chat history never answers with the id
                }
            } catch {
                dropConnection(wsTask)
            }
        }
    }

    /// Puts a message's files on the instance. False: not now (disconnected), or it can't be sent.
    private func uploadFiles(of message: OutgoingMessage) async -> Bool {
        let total = message.files.count
        defer { uploadProgress[message.id] = nil }
        for (index, file) in message.files.enumerated() where file.uploaded == nil {
            guard let source = delivery.url(of: file, in: message) else {
                fail(message.id, reason: "\(file.name) isn't on this iPhone any more")
                return false
            }
            guard let wsTask = openConnection else { return false }
            do {
                let done = try await uploadFile(at: source, name: file.name, mime: file.mime, to: message.profileId,
                                                copyOf: file.copyOf, progress: { [weak self] value in
                    self?.uploadProgress[message.id] = (Double(index) + value) / Double(total)
                }, wanted: { [weak self] in self?.isOnlyHere(message.id) == true })
                change(message.id) {
                    $0.files[index].uploaded = done
                    $0.cutUploads = 0
                }
            } catch is CancellationError {
                return false  // deleted meanwhile
            } catch let error as HostError where error.code == "DISCONNECTED" {
                uploadCutOff(message.id)
                return false
            } catch let error as HostError where error.code == "TIMEOUT" {
                // The connection may be dead: then it goes on once connected again.
                checkConnection(patience: uploadPingTimeout)
                try? await Task.sleep(nanoseconds: UInt64((uploadPingTimeout + 1) * 1_000_000_000))
                if webSocketTask === wsTask { fail(message.id, reason: error.reason) } else { uploadCutOff(message.id) }
                return false
            } catch let error as HostError {
                fail(message.id, reason: error.reason)
                return false
            } catch {
                if [NSURLErrorDomain, NSPOSIXErrorDomain].contains((error as NSError).domain) {
                    dropConnection(wsTask)  // the connection's fault, not the file's
                    uploadCutOff(message.id)
                } else if webSocketTask === wsTask {
                    fail(message.id, reason: error.localizedDescription)
                }
                return false
            }
        }
        return true
    }

    /// The connection was lost while a file was on its way: it starts again once connected, a few times.
    private func uploadCutOff(_ id: String) {
        change(id) {
            $0.cutUploads += 1
            guard $0.cutUploads >= Self.mostCutUploads else { return }
            $0.state = .failed
            $0.reason = "the connection is too weak"
        }
    }

    private func fail(_ id: String, reason: String) {
        change(id) {
            $0.state = .failed
            $0.reason = reason
        }
    }

    /// The instance has it: nothing of it needs keeping here.
    private func confirm(_ id: String) {
        guard let index = outbox.firstIndex(where: { $0.id == id }) else { return }
        delivery.deleteFiles(of: outbox.remove(at: index))
        saveOutbox()
    }

    /// Everything the instance had for this phone is here, so a message it hasn't answered with didn't arrive
    /// (or can't be told from one that did, by an older plugin).
    private func settleUnconfirmed() {
        for message in outbox where !handedNow.contains(message.id) {
            guard message.state == .handed else { continue }
            let goesAgain = resendSafe && !message.onlyByHand && message.handovers < Self.mostHandovers
            change(message.id) { $0.state = goesAgain ? .waiting : .unsure }
        }
        sendAllWaiting()
    }

    private func beginCatchUp(_ ack: HelloAckData) {
        resendSafe = ack.resend_safe == true
        confirmsMessages = ack.rev != nil
        handedNow = []
        heldMessages = []
        catchUp = ack.rev == nil ? nil : (ack.replay == "recent" ? .recent : .changes)
        if unsentUnread, let host = savedHost { restoreUnsent(for: host) }
        showUnsent()
        // An approval or answer that never got out before the connection was lost: not by itself now.
        for message in outbox where message.state == .waiting && message.onlyByHand {
            change(message.id) { Self.refuseLater(&$0) }
        }
    }

    /// Requests are answered in order, so an answer means every missed message was sent before it. For plugins
    /// that don't say `replay.done`.
    private func askWhetherCaughtUp(rev: Int, on wsTask: URLSessionWebSocketTask) async {
        do {
            _ = try await request(type: "history.fetch", profileId: profiles.first?.profile_id ?? "default",
                                  data: HistoryFetchData(before_seq: 1, limit: 1), reply: HistoryPageData.self, timeout: 600)
        } catch is DecodingError {
            // Any answer will do.
        } catch let error as HostError where error.code != "DISCONNECTED" && error.code != "TIMEOUT" {
            // An error is an answer too.
        } catch {
            dropConnection(wsTask)
            return
        }
        if webSocketTask === wsTask { caughtUp(rev: rev) }
    }

    private func caughtUp(rev: Int) {
        guard let how = catchUp else { return }
        catchUp = nil
        if how == .recent {
            let held = heldMessages
            heldMessages = []
            timeline.replaceSavedWithRecent()
            for message in held { handleIncoming(message) }
        }
        timeline.putUnsentLast()
        currentRev = max(currentRev, rev)
        if fillsInTimes { fillInMissingTimes() }
        settleUnconfirmed()
        markActiveChatRead()
        cacheChanged()
    }
    private var fillsInTimes = false
    /// Counts the connections made.
    private(set) var connections = 0

    /// Try Again under a message that wasn't delivered or may not have arrived.
    public func sendAgain(_ messageId: String) async {
        guard canSendAgain(messageId) else { return }
        guard let message = outbox.first(where: { $0.id == messageId }) else {
            // It was saved, but the agent couldn't take it: the same words as a new message.
            guard let entry = timeline.entries.first(where: { $0.id == messageId }), case .failed = entry.status else { return }
            timeline.clearFailure(id: messageId)
            await sendMessage(entry.text, files: entry.files ?? [], voice: entry.voice, about: entry.about, review: entry.review,
                              to: entry.profileId)
            return
        }
        guard message.state == .failed || message.state == .unsure else { return }
        change(messageId) {
            if $0.state == .failed {
                // The instance may not have kept its files: they go again.
                for index in $0.files.indices where $0.files[index].stored != nil { $0.files[index].uploaded = nil }
            }
            $0.state = .waiting
            $0.reason = nil
            $0.cutUploads = 0
        }
        // With a question open, trying again means it is the answer.
        if isAsking(in: message.profileId) { change(messageId) { $0.onlyByHand = true } }
        await sendWaiting(in: message.profileId)
    }

    /// Approvals and answers go only while connected (never later by themselves).
    public func canSendAgain(_ messageId: String) -> Bool {
        guard let message = outbox.first(where: { $0.id == messageId }) else { return openConnection != nil }
        return canAnswer || !(message.onlyByHand || isAsking(in: message.profileId))
    }

    /// Not while it's on its way to the instance this moment.
    public func canDeleteUnsent(_ messageId: String) -> Bool {
        guard let message = outbox.first(where: { $0.id == messageId }) else { return false }
        switch message.state {
        case .failed, .unsure: return true
        case .waiting: return openConnection == nil || !uploadProgress.isEmpty
        case .handed: return openConnection == nil
        }
    }

    /// Delete under such a message: it goes from the phone only (it isn't anywhere else, as far as Lekora knows).
    public func deleteUnsent(_ messageId: String) {
        guard canDeleteUnsent(messageId) else { return }
        confirm(messageId)
        timeline.removeOutgoing(id: messageId)
    }

    /// The chat a hands-free call is on in, if there is one.
    private(set) var callChat: String?
    private var callStateSent: Task<Void, Never>?

    /// The hands-free call with `chat` is on: its voice comes to this phone.
    func callStarted(in chat: String) {
        callChat = chat
        sendCallState()
    }

    /// Whether this phone is in a call, so the instance sends the voice only then (docs/voice.md §4): also after every
    /// connect, as the instance keeps it per connection. An older plugin answers with an error, which means nothing here.
    private func sendCallState() {
        guard case .connected = state, let wsTask = webSocketTask, let instanceId = savedHost?.instanceId else { return }
        // A call in a new chat: said once its first words have made it.
        if let callChat, newChats[callChat] != nil { return }
        let earlier = callStateSent
        callStateSent = Task { [weak self] in
            await earlier?.value  // one after the other: the last one counts
            guard let self, self.webSocketTask === wsTask else { return }
            let envelope = self.addressed("call.state", for: self.callChat ?? self.activeProfileId,
                                         instanceId: instanceId, data: CallStateData(on: self.callChat != nil))
            try? await self.send(envelope, on: wsTask)
        }
    }

    /// The hands-free call ended: words still on their way go as an ordinary message.
    func callEnded(in chat: String) {
        if callChat != nil {
            callChat = nil
            sendCallState()
        }
        for message in outbox where message.profileId == chat && message.handsFree {
            change(message.id) {
                $0.handsFree = false
                $0.heard = nil
            }
        }
    }

    /// The user deleted this agent or group here: what was still waiting for any of its chats goes too. (One that's
    /// only missing from the list keeps its messages: it may be back in a moment.)
    private func deleteUnsent(in agent: String) {
        for message in outbox where ChatKey.agent(of: message.profileId) == agent { confirm(message.id) }
        for key in Set(drafts.keys).union(draftAttachments.keys).union(draftRecordings.keys).union([agent])
        where ChatKey.agent(of: key) == agent {
            drafts[key] = nil
            draftAttachments[key] = nil
            draftRecordings[key] = nil
        }
    }

    // MARK: Is the connection still there?

    /// Asks the instance for a sign of life. A check that fails, or gets no answer while nothing else arrives
    /// either, counts as disconnected.
    private func checkConnection(patience: TimeInterval? = nil) {
        guard let wsTask = webSocketTask else { return }
        let check = UUID()
        let asked = Date()
        openChecks.insert(check)
        wsTask.sendPing { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.openChecks.remove(check)
                if error != nil { self.dropConnection(wsTask) }
            }
        }
        // On a slow connection the answer waits behind the piece of a file that's on its way.
        let wait = patience ?? (uploadsRunning > 0 ? uploadPingTimeout : pingTimeout)
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard let self, self.openChecks.remove(check) != nil, self.lastHeard < asked else { return }
            self.dropConnection(wsTask)
        }
    }

    private func checkConnection(ifUnconfirmed id: String, on wsTask: URLSessionWebSocketTask) {
        let wait = confirmationWait
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard let self, self.webSocketTask === wsTask, self.isOnlyHere(id) else { return }
            self.checkConnection()
        }
    }

    /// The connection is dead, whatever iOS thinks.
    private func dropConnection(_ wsTask: URLSessionWebSocketTask) {
        guard webSocketTask === wsTask else { return }
        wsTask.cancel(with: .goingAway, reason: nil)
        handleDisconnection()
    }

    // MARK: - Unread (docs/chat-history.md)

    /// A chat has replies newer than its read marker.
    public func hasUnread(_ profileId: String) -> Bool {
        guard hostTracksRead else { return false }
        let marker = readMarkers[profileId] ?? 0
        return timeline.entries.contains { $0.profileId == profileId && Self.isNews($0, after: marker) }
    }

    private static func isNews(_ entry: ChatEntry, after marker: Int) -> Bool {
        (entry.seq ?? 0) > marker && (entry.role == .agent || entry.role == .prompt || entry.notice == StatusUpdates.important)
    }

    // MARK: - Several chats per agent (docs/multiple-chats.md, protocol.md §37)
    //
    // A chat is named by its key (`ChatKey`): wherever this class takes a chat's `profileId`, it takes a key.
    // What is about the agent (commands, voice, files, All Chats) may be asked with any of its chats' keys.
    // With a plugin that keeps one chat per agent, no key is ever anything but the agent.

    /// The instance keeps several chats per agent (`hello.ack.chats`). False: one each, and no `chat_id` is sent.
    @Published public private(set) var hasMultipleChats = false
    /// The live chats the instance told of (`hello.ack.chats`, `chat.updated`), and new ones made here, by key.
    @Published public private(set) var liveChats: [String: LiveChat] = [:]
    /// Chats made here that the instance hasn't heard of yet: key -> the project it starts in ("" none).
    private var newChats: [String: String] = [:]
    /// Conversations this phone is deleting: no news about their chats closing.
    private var deletingSessions: Set<String> = []
    /// An agent's chats besides its main one that the instance lists at most.
    private static let listedChats = 20

    /// The agent of the open chat (for a group, the group's key).
    public var activeAgentId: String { ChatKey.agent(of: activeProfileId) }

    /// An agent's live chats, the one used last first. (Not new ones that were left empty.)
    public func liveChats(of agent: String) -> [LiveChat] {
        liveChats.values
            .filter { $0.profile_id == agent && (newChats[$0.key] == nil || $0.key == activeProfileId || hasContent($0.key)) }
            .sorted { ($0.last_at ?? 0, $1.key) > ($1.last_at ?? 0, $0.key) }
    }

    /// Something is in this chat on this phone, sent or not.
    private func hasContent(_ key: String) -> Bool {
        timeline.entries.contains { $0.profileId == key } || outbox.contains { $0.profileId == key }
            || drafts[key]?.isEmpty == false || draftAttachments[key]?.isEmpty == false
            || draftRecordings[key] != nil || callChat == key
    }

    /// New Chat: opens a fresh chat at once (nothing is sent until its first message) and returns its key.
    /// `projectId`: the chat starts in that project. Nil: the instance keeps one chat per agent, so use
    /// `startNewChat`.
    /// `leaving`: the chat on screen, when something is held there that only the screen knows of (a photo, a
    /// recording): it isn't taken for an empty one. `show` false: it's made without going to it.
    public func newChat(with agent: String, projectId: String? = nil, leaving: String? = nil,
                        show: Bool = true) -> String? {
        let agent = ChatKey.agent(of: agent)
        guard hasMultipleChats, !GroupData.isKey(agent), savedHost != nil,
              profiles.contains(where: { $0.profile_id == agent }) else { return nil }
        // One that was left empty is used again.
        let key = newChats.keys.sorted().first { ChatKey.agent(of: $0) == agent && $0 != leaving && !hasContent($0) }
            ?? ChatKey.new(for: agent).raw
        liveChats[key] = nil
        noteNewChat(key, projectId: projectId)
        if show { openAgent(key) }
        cacheChanged()
        return key
    }

    /// Something written here and not sent: words, files or a recording.
    private func holdsUnsent(_ key: String) -> Bool {
        drafts[key]?.isEmpty == false || draftAttachments[key]?.isEmpty == false || draftRecordings[key] != nil
    }

    /// A new chat with only that in it: nothing else would show that it's there.
    func isDraftOnly(_ key: String) -> Bool {
        newChats[key] != nil && holdsUnsent(key) && !timeline.entries.contains { $0.profileId == key }
    }

    /// The new chats of a project with only a draft in them.
    func draftOnlyChats(in projectId: String) -> [String] {
        newChats.filter { $0.value == projectId && isDraftOnly($0.key) }.keys.sorted()
    }

    /// An agent's new chats with only a draft in them.
    func draftOnlyChats(of agent: String) -> [String] {
        newChats.keys.filter { ChatKey.agent(of: $0) == agent && isDraftOnly($0) }.sorted()
    }

    /// The cards of draft-only chats follow what's typed.
    private var shownDraftOnly: Set<String> = []

    private func noteDraftOnlyChats() {
        guard !newChats.isEmpty || !shownDraftOnly.isEmpty else { return }
        let now = Set(newChats.keys.filter(isDraftOnly))
        guard now != shownDraftOnly else { return }
        shownDraftOnly = now
        objectWillChange.send()
    }

    /// The live chat on this conversation of the agent's, if one is.
    func liveChatKey(onSession sessionId: String?, of agent: String) -> String? {
        guard hasMultipleChats, let sessionId else { return nil }
        return liveChats(of: agent).first { (currentChat[$0.key] ?? $0.session_id) == sessionId }?.key
    }

    /// A new chat its first message hasn't made yet: it can't be asked about, or called with a live voice.
    func isNotMadeYet(_ key: String) -> Bool { newChats[key] != nil }

    private func noteNewChat(_ key: String, projectId: String?) {
        newChats[key] = projectId ?? ""
        var chat = liveChats[key] ?? LiveChat(profile_id: ChatKey.agent(of: key), chat_id: ChatKey(key).chatId,
                                               last_at: Date().timeIntervalSince1970)
        chat.project_id = projectId
        liveChats[key] = chat
    }

    /// Shows a chat (or a group); new messages go to it. An agent that was off on this iPhone is switched on.
    public func showChat(_ key: String) {
        openAgent(key)
    }

    /// Opens a past conversation as a live chat (`chat.open`) and returns its key. It doesn't change what's on
    /// screen: the answer can be slow, so whoever asked shows it (`showChat`) only if the user is still there.
    /// With one chat per agent this is Continue Here, and returns the agent.
    public func openChat(_ sessionId: String, in agent: String) async throws -> String {
        let agent = ChatKey.agent(of: agent)
        guard hasMultipleChats, !GroupData.isKey(agent) else {
            try await continueChat(sessionId, in: agent)
            return agent
        }
        func open() async throws -> ChatOpenResult {
            try await request(type: "chat.open", profileId: agent, data: ChatOpenData(session_id: sessionId),
                              reply: ChatOpenResult.self, timeout: 30)
        }
        let opened: ChatOpenResult
        do {
            opened = try await open()
        } catch let error as HostError where error.code == "NEEDS_PERMISSION" {
            try await allowContinuity()  // the tap is the go-ahead, as for Continue Here
            opened = try await open()
        }
        let key = ChatKey(profileId: agent, chatId: opened.chat_id).raw
        var chat = liveChats[key] ?? LiveChat(profile_id: agent, chat_id: opened.chat_id,
                                               last_at: Date().timeIntervalSince1970)
        chat.session_id = opened.session_id
        liveChats[key] = chat
        newChats[key] = nil
        currentChat[key] = opened.session_id
        cacheChanged()
        await loadConversation(opened.session_id, in: key)  // its messages may not be on the phone yet
        return key
    }

    /// Any of the agent's chats has unread replies.
    public func agentHasUnread(_ agent: String) -> Bool {
        guard hostTracksRead else { return false }
        return timeline.entries.contains {
            ChatKey.agent(of: $0.profileId) == agent && Self.isNews($0, after: readMarkers[$0.profileId] ?? 0)
        }
    }

    /// Any of the agent's chats is at work or waiting for an answer.
    public func agentIsWorking(_ agent: String) -> Bool {
        agentActivity.keys.contains { ChatKey.agent(of: $0) == agent }
            || liveChats.values.contains { $0.profile_id == agent && ($0.working == true || $0.needs_you == true) }
            || timeline.entries.contains { ChatKey.agent(of: $0.profileId) == agent && Self.isAtWork($0) }
    }

    /// The envelope of a message about a chat: whose it is, and which of the agent's chats.
    private func addressed<T: Codable>(_ type: String, for key: String?, instanceId: String, data: T) -> Envelope<T> {
        let chat = key.map(ChatKey.init)
        // A chat that isn't made yet can't be named, except for its voice switch (kept until it is).
        let chatId = hasMultipleChats && Self.saysWhichChat(type) ? chat?.chatId : nil
        return Envelope(type: type, instance_id: instanceId, profile_id: chat?.profileId,
                        chat_id: Self.beforeFirstMessage(type) ? chatId
                            : chatId.flatMap { newChats[$0] == nil ? $0 : nil }, data: data)
    }

    /// The messages that say which of the agent's chats they're about; the others only say whose (protocol.md §37).
    private nonisolated static func saysWhichChat(_ type: String) -> Bool {
        ["chat.read", "history.fetch", "prompt.respond", "delegation.stop", "model.picker",
         "voice.log", "voice.timing", "call.state"].contains(type)
            || ["settings.", "status_updates.", "live.", "voice.settings."].contains { type.hasPrefix($0) }
    }

    private nonisolated static func beforeFirstMessage(_ type: String) -> Bool { type.hasPrefix("voice.settings.") }

    private static func preview(_ text: String) -> String { String(text.prefix(140)) }

    private static func atRest(_ chat: LiveChat) -> LiveChat {
        var chat = chat
        chat.working = nil
        chat.needs_you = nil
        return chat
    }

    /// The chats `hello` told of; nil: a plugin that keeps one chat per agent.
    private func takeLiveChats(_ listed: [LiveChat]?) {
        guard let listed else { return keepOneChatPerAgent() }
        hasMultipleChats = true
        var fresh = Dictionary(listed.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        for key in fresh.keys { newChats[key] = nil }
        let listedPerAgent = Dictionary(grouping: fresh.keys.filter { ChatKey($0).isExtra }, by: ChatKey.agent(of:))
            .mapValues(\.count)
        // Chats held here that weren't listed: gone, unless the agent has more than are listed.
        let held = Set(liveChats.keys).union(timeline.entries.filter { $0.seq != nil }.map(\.profileId))
        for key in held where ChatKey(key).isExtra && fresh[key] == nil && newChats[key] == nil {
            if !isListed(key) { continue }  // its agent is away for now: what was typed for it waits
            if listedPerAgent[ChatKey.agent(of: key), default: 0] < Self.listedChats {
                chatRemoved(key)
            } else if let known = liveChats[key] {
                fresh[key] = Self.atRest(known)
            }
        }
        for key in newChats.keys { fresh[key] = liveChats[key] }
        liveChats = fresh
        for chat in listed {
            if let session = chat.session_id { currentChat[chat.key] = session }
        }
        cacheChanged()
    }

    /// The instance keeps one chat per agent (an older plugin, or one gone back to): what was in other chats is in
    /// the main one there, and so it is here.
    private func keepOneChatPerAgent() {
        hasMultipleChats = false
        let keys = Set(timeline.entries.map(\.profileId)).union(liveChats.keys).union(newChats.keys)
            .union(outbox.map(\.profileId)).union(drafts.keys).union(draftAttachments.keys).union(draftRecordings.keys)
        liveChats = [:]
        newChats = [:]
        for key in keys.sorted() where ChatKey(key).isExtra {
            // Written for another chat: the user decides whether it goes to this one.
            for index in outbox.indices where outbox[index].profileId == key {
                if outbox[index].state == .waiting {
                    outbox[index].state = .failed
                    outbox[index].reason = "that chat isn't there any more"
                } else if outbox[index].state == .handed {
                    outbox[index].state = .unsure
                }
                timeline.updateOutgoing(id: outbox[index].id, status: outbox[index].status,
                                        files: Self.shownFiles(outbox[index]))
            }
            timeline.move(from: key, to: ChatKey.agent(of: key))
            moveUnsent(from: key, to: ChatKey.agent(of: key))
            readMarkers[key] = nil
        }
    }

    /// What was written in `old` and isn't on the instance yet, and the screen if it shows it, go to `new`.
    private func moveUnsent(from old: String, to new: String) {
        var moved = false
        for index in outbox.indices where outbox[index].profileId == old {
            outbox[index].profileId = new
            moved = true
        }
        timeline.move(from: old, to: new, unsentOnly: true)
        if let text = drafts.removeValue(forKey: old), !text.isEmpty {
            drafts[new] = [drafts[new], text].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
        }
        if let files = draftAttachments.removeValue(forKey: old) { draftAttachments[new, default: []] += files }
        if let note = draftRecordings.removeValue(forKey: old), draftRecordings[new] == nil { draftRecordings[new] = note }
        if activeProfileId == old {
            followed = (old, new)
            activeProfileId = new
        }
        if moved { saveOutbox() }
    }

    /// The chat on screen moved on to another (`moveUnsent`), not yet taken up by the screen.
    private var followed: (from: String, to: String)?

    /// Whether going from `old` to `new` on screen is the chat itself moving on: then what's written there
    /// has gone with it already, and must not be put back under `old`. True once.
    func takeFollow(from old: String, to new: String) -> Bool {
        guard let followed, followed == (old, new) else { return false }
        self.followed = nil
        return true
    }

    /// A chat this phone already has something of.
    private func knowsChat(_ key: String) -> Bool {
        !ChatKey(key).isExtra || liveChats[key] != nil || newChats[key] != nil
            || timeline.entries.contains { $0.profileId == key }
    }

    /// `chat.updated`: a chat was made or something about it changed.
    private func chatUpdated(_ chat: LiveChat) {
        let key = chat.key
        guard hasMultipleChats else { return }
        if chat.removed == true { return chatRemoved(key) }
        let isNew = newChats.removeValue(forKey: key) != nil
        if liveChats[key] != chat { liveChats[key] = chat }
        if let session = chat.session_id, currentChat[key] != session { currentChat[key] = session }
        if let read = chat.read, read > readMarkers[key] ?? 0 { readMarkers[key] = read }
        if isNew { chatBegan(key) }
        cacheChanged()
    }

    /// A message of this chat arrived: it's there, and used last.
    private func chatSaid(_ key: String, _ message: ChatMessageData) {
        guard hasMultipleChats, !GroupData.isKey(key) else { return }
        let isNew = newChats.removeValue(forKey: key) != nil
        var chat = liveChats[key] ?? LiveChat(profile_id: ChatKey.agent(of: key), chat_id: ChatKey(key).chatId)
        if message.seq >= timeline.newestSeq(for: key) ?? 0 {
            if let at = message.date?.timeIntervalSince1970, at > chat.last_at ?? 0 { chat.last_at = at }
            if message.role != "system", !message.text.isEmpty { chat.preview = Self.preview(message.text) }
        }
        if message.card != nil, chat.needs_you == true { chat.needs_you = openPrompt(for: key) != nil }
        if liveChats[key] != chat { liveChats[key] = chat }
        if isNew { chatBegan(key) }
    }

    /// The instance knows a chat made here now.
    private func chatBegan(_ key: String) {
        if key == activeProfileId { refreshSettingsSoon(key) }
        if key == callChat { sendCallState() }
    }

    /// A chat is gone (its conversation was deleted and nothing is left in it).
    private func chatRemoved(_ key: String) {
        guard ChatKey(key).isExtra else { return }
        let session = liveChats[key]?.session_id ?? currentChat[key]
        liveChats[key] = nil
        currentChat[key] = nil
        chatSettings[key] = nil
        statusUpdates[key] = nil
        readMarkers[key] = nil
        agentActivity[key] = nil
        cacheChanged()
        if outbox.contains(where: { $0.profileId == key }) {
            // What's still waiting to go there makes it again.
            timeline.removeSaved(for: key)
            noteNewChat(key, projectId: nil)
            return
        }
        timeline.removeEntries(for: key)
        newChats[key] = nil
        drafts[key] = nil
        draftAttachments[key] = nil
        draftRecordings[key] = nil
        guard activeProfileId == key else { return }
        activeProfileId = ChatKey.agent(of: key)
        if chatOpen, !(session.map(deletingSessions.contains) ?? false) {
            news = "That chat was deleted, so you're in \(agentName(key))'s main chat."
        }
        markActiveChatRead()
    }

    // MARK: - Status Updates (docs/status-updates.md)

    /// The chat's setting: "minimal" (the default) or "all".
    public func statusUpdates(for chat: String) -> String {
        statusUpdates[chat] == StatusUpdates.all ? StatusUpdates.all : StatusUpdates.minimal
    }

    /// What the chat shows: its messages without the notices its Status Updates setting hides.
    public func visibleEntries(for chat: String) -> [ChatEntry] {
        let setting = statusUpdates[chat]
        return timeline.entries(for: chat).filter { !StatusUpdates.hides($0, setting: setting) }
    }

    /// Saved on the instance, so every phone (and a new one) shows the same.
    public func setStatusUpdates(_ value: String, for chat: String) async throws {
        let before = statusUpdates[chat]
        statusUpdates[chat] = value
        do {
            let saved = try await request(type: "status_updates.set", profileId: chat,
                                          data: StatusUpdatesData(value: value), reply: StatusUpdatesData.self,
                                          timeout: 15)
            statusUpdates[chat] = saved.value
        } catch {
            statusUpdates[chat] = before
            throw error
        }
        cacheChanged()
    }

    /// Another agent this phone uses has unread replies.
    public var otherAgentsHaveUnread: Bool { otherAgentsWithUnread > 0 }

    /// How many other agents have unread replies (the count by the chat's back button).
    public var otherAgentsWithUnread: Int {
        enabledProfiles.filter { $0.profile_id != activeAgentId && agentHasUnread($0.profile_id) }.count
    }

    /// Each agent's avatar colours, unique among the host's agents (and, while there are
    /// colours left, different from the agents of computers paired earlier).
    public var avatarPalettes: [String: Int] {
        var palettes = LKAgentLook.assignPalettes(profiles.map(\.profile_id), avoiding: palettesTakenElsewhere())
        for key in Set(liveChats.keys).union([activeProfileId]) where ChatKey(key).isExtra {
            palettes[key] = palettes[ChatKey.agent(of: key)]  // a chat's colours are its agent's
        }
        return palettes
    }

    /// Called once pairing succeeded and the computer is saved (`HostsModel` adds it).
    var onPaired: ((GatewayClient) -> Void)?

    /// Colours used by the agents of computers paired before this one (set by `HostsModel`).
    var palettesTakenElsewhere: () -> Set<Int> = { [] }

    /// Unsent text per agent, kept while switching between chats (as Messages does) and after quitting.
    public var drafts: [String: String] = [:] {
        didSet {
            guard drafts != oldValue else { return }
            saveDraftsSoon()
            noteDraftOnlyChats()
        }
    }
    private var draftSaveTask: Task<Void, Never>?

    private func saveDraftsSoon() {
        guard savedHost != nil, !isShutDown, draftSaveTask == nil else { return }
        draftSaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            self?.saveDraftsNow()
        }
    }

    private func saveDraftsNow() {
        draftSaveTask?.cancel()
        draftSaveTask = nil
        guard !isShutDown, let host = savedHost else { return }
        if unsentUnread { restoreUnsent(for: host) }
        if !unsentUnread { delivery.save(drafts: drafts, instanceId: host.instanceId) }
    }

    /// Photos and files chosen but not sent yet, per agent, while the app runs.
    public var draftAttachments: [String: [LKPendingAttachment]] = [:] {
        didSet { if draftAttachments != oldValue { noteDraftOnlyChats() } }
    }
    /// A recorded voice note not sent yet, per agent, while the app runs.
    var draftRecordings: [String: VoiceRecorder.Draft] = [:] {
        didSet { noteDraftOnlyChats() }
    }
    /// The user's own voice personality per agent while it couldn't be saved (docs/voice.md).
    public var unsavedVoiceWords = ByAgent<String>()
    /// Counts New Chats per agent, so the chat on screen stops reading the old one aloud.
    @Published public private(set) var newChatStarts: [String: Int] = [:]

    /// The agents this phone uses, most recent conversation first; agents with no messages
    /// keep the host's order at the end (docs/agents-home.md).
    public var agentsByRecency: [ProfileData] {
        // Notices the chat hides don't move it up (docs/status-updates.md).
        let shown = timeline.entries.filter { !StatusUpdates.hides($0, setting: statusUpdates[$0.profileId]) }
        let newest = Dictionary(grouping: shown) { ChatKey.agent(of: $0.profileId) }.mapValues { entries in
            // A message on its way counts as the newest of all (one that failed doesn't keep its chat on top).
            entries.compactMap { $0.seq ?? (Self.isOnItsWay($0) ? Int.max : nil) }.max() ?? Int.min
        }
        return enabledProfiles.enumerated().sorted { a, b in
            let left = newest[a.element.profile_id] ?? Int.min
            let right = newest[b.element.profile_id] ?? Int.min
            return left != right ? left > right : a.offset < b.offset
        }.map(\.element)
    }

    private static func isOnItsWay(_ entry: ChatEntry) -> Bool {
        switch entry.status {
        case .failed, .unconfirmed: return false
        default: return true
        }
    }

    /// When an agent's chat last changed, for ordering agents across computers (seq numbers
    /// are per computer). An unsent message counts as now; nil = no dated messages.
    public func newestActivity(for profileId: String) -> Date? {
        // An agent's: any of its chats.
        timeline.entries.filter {
            ($0.profileId == profileId || ChatKey.agent(of: $0.profileId) == profileId)
                && !StatusUpdates.hides($0, setting: statusUpdates[$0.profileId])
        }.compactMap { $0.seq == nil && Self.isOnItsWay($0) ? Date() : $0.date }.max()
    }

    /// The chat screen tells the client when it's on screen with the app in front.
    public func setChatVisible(_ visible: Bool, open: Bool? = nil) {
        chatVisible = visible
        chatOpen = open ?? visible
        if !chatOpen { leaveDeletedGroup() }
        if visible { markActiveChatRead() }
    }

    /// Marks the open chat read up to its newest message, here and on the host (which tells
    /// the user's other phones). Remembered offline and sent after reconnecting.
    private func markActiveChatRead() {
        guard chatVisible, let newest = timeline.newestSeq(for: activeProfileId),
              newest > readMarkers[activeProfileId] ?? 0 else { return }
        readMarkers[activeProfileId] = newest
        cacheChanged()
        sendRead(profileId: activeProfileId, seq: newest)
    }

    private func sendRead(profileId: String, seq: Int) {
        guard case .connected = state, hostTracksRead, let wsTask = webSocketTask,
              let instanceId = savedHost?.instanceId else { return }
        let envelope = addressed("chat.read", for: profileId, instanceId: instanceId, data: ChatReadData(seq: seq))
        Task { [weak self] in try? await self?.send(envelope, on: wsTask) }
    }

    /// The host's markers after `hello` (`chats`: each live chat's own): keep the furthest of the host's and this
    /// phone's. Returns the reading done here that the host hasn't had yet.
    private func mergeReadMarkers(_ host: [String: Int]?, chats: [LiveChat]?) -> [String: Int] {
        guard var host else {
            hostTracksRead = false
            return [:]
        }
        for chat in chats ?? [] { host[chat.key] = max(host[chat.key] ?? 0, chat.read ?? 0) }
        hostTracksRead = true
        var merged = host
        var unsent: [String: Int] = [:]
        for (key, local) in readMarkers {
            if let there = host[key] {
                guard local > there else { continue }
                merged[key] = local
                unsent[key] = local
            } else if ChatKey(key).isExtra, liveChats[key] != nil {
                merged[key] = local  // not one of the chats listed this time
            }
        }
        readMarkers = merged
        return unsent
    }

    /// Messages cached before the host sent times: fetch each such agent's newest page again
    /// so they get their times (docs/agents-home.md). Nothing cached is thrown away.
    private func fillInMissingTimes() {
        let agents = Set(timeline.entries.filter { $0.seq != nil && $0.date == nil }.map(\.profileId))
        guard !agents.isEmpty else { return }
        Task { [weak self] in
            for profileId in agents.sorted() {
                guard let self, case .connected = self.state else { return }
                guard let page = try? await self.request(
                    type: "history.fetch", profileId: profileId,
                    data: HistoryFetchData(before_seq: nil, limit: 100),
                    reply: HistoryPageData.self, timeout: 20) else { continue }
                self.applyPage(page.messages, hasMore: page.has_more, for: profileId)
            }
        }
    }

    // MARK: - Chat settings (docs/chat-settings.md)

    /// Each agent chat's settings as last read from Hermes.
    @Published public private(set) var chatSettings: [String: ChatSettingsData] = [:]
    private var settingsRefresh: [String: Task<Void, Never>] = [:]

    /// Reads a chat's settings from Hermes. Keeps the last ones if the host can't answer.
    public func loadSettings(for profileId: String) async {
        guard let settings = try? await request(type: "settings.get", profileId: profileId, data: EmptyData(),
                                                reply: ChatSettingsData.self, timeout: 20) else { return }
        if chatSettings[profileId] != settings { chatSettings[profileId] = settings }
    }

    /// Changes a setting through Hermes' own command; shown straight away, then re-read.
    public func changeSetting(_ key: String, to value: SettingValue, in profileId: String) async throws {
        let before = chatSettings[profileId]
        applyLocally(key, value, in: profileId)
        do {
            _ = try await request(type: "settings.set", profileId: profileId, data: SettingChangeData(key: key, value: value),
                                  reply: SettingCommandResult.self, timeout: 20)
        } catch {
            chatSettings[profileId] = before  // refused or no answer: back to what Hermes had
            refreshSettingsSoon(profileId)  // an answer that got lost may still have worked
            throw error
        }
        refreshSettingsSoon(profileId)
    }

    /// New chat, compress, undo, retry: Hermes' own commands.
    public func runChatAction(_ action: String, in profileId: String) async throws {
        _ = try await request(type: "settings.action", profileId: profileId, data: SettingActionData(action: action),
                              reply: SettingCommandResult.self, timeout: 20)
        refreshSettingsSoon(profileId)
    }

    /// New Chat: Hermes' own `/new`. The user already chose it in the app, so Hermes' "Confirm /new"
    /// card is answered for them, this once (nothing in Hermes' settings changes, and a typed /new still
    /// asks). The old chat stays in All Chats. While the agent is working, Hermes doesn't ask: it stops the
    /// work at once. So then this throws `NewChatWouldStopWork`, with nothing sent, until the user has said
    /// `stoppingWork`. Returns once the chat has moved on, or after a few seconds: true when it moved (which
    /// only means something if the chat it was on was known).
    @discardableResult
    public func startNewChat(in profileId: String, stoppingWork: Bool = false) async throws -> Bool {
        guard stoppingWork || !isBusy(profileId) else { throw NewChatWouldStopWork() }
        // Which chat this is, if it isn't known yet: else learning it later would look like the fresh one.
        if currentChat[profileId] == nil { await loadChats(for: profileId) }
        var session = currentChat[profileId]
        let earlier = Set(questions(about: "/new", in: profileId).map(\.id))
        try await runChatAction("new", in: profileId)
        newChatStarts[profileId, default: 0] += 1
        var answered = false
        for _ in 0..<60 {
            if !answered, let card = questions(about: "/new", in: profileId).first(where: { !earlier.contains($0.id) }) {
                answered = true
                session = currentChat[profileId]
                _ = try await answerApproval(card, in: profileId, choice: "once")
            }
            if currentChat[profileId] != session { return true }  // on the fresh one
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        await loadChats(for: profileId)  // the news of it may not have reached this phone
        return currentChat[profileId] != session
    }

    /// Undo Last Turn: Hermes' own `/undo`. The app has asked already, so Hermes' "Confirm /undo" card is
    /// answered for the user, this once. Hermes may also be set not to ask.
    public func undoLastTurn(in profileId: String) async throws {
        let earlier = Set(questions(about: "/undo", in: profileId).map(\.id))
        try await runChatAction("undo", in: profileId)
        Task { [weak self] in
            for _ in 0..<50 {
                guard let self else { return }
                if let card = self.questions(about: "/undo", in: profileId).first(where: { !earlier.contains($0.id) }) {
                    _ = try? await self.answerApproval(card, in: profileId, choice: "once")
                    return
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }

    /// Whether an agent is in the middle of something a new chat would stop: working, writing, or waiting
    /// for the user's answer (Hermes sends no signs of life meanwhile).
    public func isBusy(_ profileId: String) -> Bool {
        agentActivity[profileId] != nil || timeline.entries(for: profileId).contains(where: Self.isAtWork)
    }

    /// Being written, or waiting for your answer.
    private static func isAtWork(_ entry: ChatEntry) -> Bool {
        entry.status == .streaming
            || (entry.card.map { ($0.kind == .approval || $0.kind == .question || $0.kind == .login) && $0.isOpen(now: Date()) } ?? false)
    }

    /// Hermes' open "Confirm /…" cards for a command in an agent's chat.
    private func questions(about command: String, in profileId: String) -> [PromptCard] {
        timeline.entries(for: profileId).compactMap(\.card).filter { card in
            card.kind == .confirm && card.isOpen(now: Date())
                && ((card.title ?? "") + " " + (card.description ?? "")).contains(command)
        }
    }

    private func applyLocally(_ key: String, _ value: SettingValue, in profileId: String) {
        guard var settings = chatSettings[profileId] else { return }
        switch (key, value) {
        case ("yolo", .flag(let on)): settings.yolo = on
        case ("show_reasoning", .flag(let on)): settings.show_reasoning = on
        case ("fast", .text(let mode)): settings.fast = mode
        case ("approvals", .text(let mode)): settings.approvals = mode
        case ("reasoning", .text(let effort)) where effort != "reset":
            settings.reasoning = .init(effort: effort, this_chat: true)
        case ("personality", .text(let name)): settings.personality?.current = name
        case ("title", .text(let title)): settings.title = title
        default: break
        }
        chatSettings[profileId] = settings
    }

    /// Hermes applies a command a moment after it arrives: read the settings again then.
    private func refreshSettingsSoon(_ profileId: String) {
        settingsRefresh[profileId]?.cancel()
        settingsRefresh[profileId] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            await self?.loadSettings(for: profileId)
        }
    }

    // MARK: - Slash commands (docs/slash-commands.md)

    /// Each agent's commands, as its Hermes profile offers them (refreshed when its chat opens).
    @Published public private(set) var commands = ByAgent<[SlashCommand]>()

    /// Asks the host for an agent's commands. Keeps the last list if the host can't answer.
    public func loadCommands(for profileId: String) async {
        guard let result = try? await request(type: "commands.list", profileId: profileId, data: EmptyData(),
                                              reply: CommandsListResult.self, timeout: 15) else { return }
        if commands[profileId] != result.commands {
            commands[profileId] = result.commands
        }
    }

    // MARK: - Approval and question cards (docs/prompts.md)

    /// The newest card in an agent's chat that the agent is waiting on you to answer.
    public func openPrompt(for profileId: String, now: Date = Date()) -> PromptCard? { openPrompts(for: profileId, now: now).last }

    /// The one card a call shows: the approval waiting longest (Hermes gives an answer to that one, so a newer
    /// one on screen would let another command run), else the one being read (`keeping`), else the newest.
    public func callPrompt(for profileId: String, keeping id: String? = nil, now: Date = Date()) -> PromptCard? {
        let open = openPrompts(for: profileId, now: now)
        return open.first { $0.kind == .approval } ?? open.first { $0.id == id } ?? open.last
    }

    private func openPrompts(for profileId: String, now: Date) -> [PromptCard] {
        timeline.entries(for: profileId).compactMap(\.card).filter { $0.isOpen(now: now) && $0.needsAttention }
    }

    /// Switches the model from a model-picker card. `needs_confirmation` comes back with
    /// Hermes' reason (e.g. an expensive model); call again with `confirmed` to go ahead.
    public func pickModel(_ card: PromptCard, in profileId: String, model: String, provider: String,
                          confirmed: Bool = false, scope: String? = nil) async throws -> (status: String, message: String?) {
        let ack = try await respondAck(profileId: profileId, PromptRespondData(
            card_id: card.id, model: model, provider: provider, confirmed: confirmed ? true : nil, scope: scope))
        // A card in the chat is "chosen" either way; only newer plugins say that Hermes confirmed it.
        return (ack.switched == true ? "switched" : ack.status, ack.message)
    }

    /// Prices and abilities of a provider's models: OpenRouter's whole tool-capable catalog,
    /// or the given models of another provider where Hermes knows them.
    public func modelCatalog(provider: String, models: [String] = [], in profileId: String) async throws -> CatalogResult {
        try await request(type: "models.catalog", profileId: profileId,
                          data: CatalogRequestData(provider: provider, models: models),
                          reply: CatalogResult.self, timeout: 30)
    }

    /// The companies running a model, and this agent's routing choice for it. `provider` nil: OpenRouter.
    public func modelHosts(_ model: String, provider: String? = nil, in profileId: String) async throws -> HostsResult {
        try await request(type: "models.hosts", profileId: profileId, data: ModelRequestData(model: model, provider: provider),
                          reply: HostsResult.self, timeout: 30)
    }

    /// Saves which companies may run a model (in the agent's Hermes settings, backed up first).
    public func setRouting(_ model: String, provider: String? = nil, mode: String, hosts: [String] = [], noTraining: Bool = false,
                           sort: String? = nil, in profileId: String) async throws -> RoutingChoice {
        try await request(type: "models.routing.set", profileId: profileId,
                          data: RoutingRequestData(model: model, provider: provider, mode: mode, hosts: hosts,
                                                   no_training: noTraining, sort: sort),
                          reply: RoutingChoice.self, timeout: 30)
    }

    /// The Model button (docs/model-picker.md): Hermes' own model list for this agent, for this
    /// phone only. Nothing is said or shown in the chat (typing /model still shows a card).
    /// Throws with Hermes' reason when it doesn't open its list (e.g. the agent is busy).
    public func openModelPicker(in profileId: String) async throws -> PromptCard {
        try await request(type: "model.picker", profileId: profileId, data: EmptyData(),
                          reply: ModelPickerResult.self, timeout: 45).card
    }

    /// The Model button's list was put away without choosing: the host forgets it.
    public func cancelModelPicker(_ card: PromptCard, in profileId: String) async {
        _ = try? await respondAck(profileId: profileId, PromptRespondData(card_id: card.id, cancel: true))
    }

    /// Answers an approval card: `once`, `session`, `always` or `deny` (with an optional reason).
    @discardableResult
    public func answerApproval(_ card: PromptCard, in profileId: String, choice: String,
                               reason: String? = nil) async throws -> String {
        try await respond(profileId: profileId, PromptRespondData(card_id: card.id, choice: choice, reason: reason))
    }

    /// Answers a question card with one or more of its options, or with typed text.
    @discardableResult
    public func answerQuestion(_ card: PromptCard, in profileId: String,
                               answers: [String]? = nil, text: String? = nil) async throws -> String {
        try await respond(profileId: profileId, PromptRespondData(card_id: card.id, answers: answers, text: text))
    }

    /// Login cards whose login is on its way into the Vault: "Saving…" until the card says how it went.
    @Published public private(set) var savingLogins: Set<String> = []

    /// Saves what was typed on a login card into the agent's Vault (docs/vault.md). Sent now or not at all:
    /// it never goes in the outbox, and neither value is kept here.
    @discardableResult
    public func saveLogin(_ card: PromptCard, in profileId: String, username: String, password: String) async throws -> String {
        guard isOnline else {
            throw HostError(code: "OFFLINE", reason: "Not connected to your Hermes instance. Nothing was sent.")
        }
        savingLogins.insert(card.id)
        do {
            let ack = try await request(type: "prompt.respond", profileId: profileId,
                                        data: LoginAnswerData(card_id: card.id, username: username, password: password),
                                        reply: PromptRespondAckData.self, timeout: 60)
            timeline.setCardStatus(cardId: ack.card_id, status: ack.status)
            if ack.status != "pending" { savingLogins.remove(card.id) }  // else its next update says
            return ack.status
        } catch {
            savingLogins.remove(card.id)
            throw error
        }
    }

    private func respond(profileId: String, _ data: PromptRespondData) async throws -> String {
        try await respondAck(profileId: profileId, data).status
    }

    private func respondAck(profileId: String, _ data: PromptRespondData) async throws -> PromptRespondAckData {
        // Switching models can take a while (Hermes checks the provider).
        let ack = try await request(type: "prompt.respond", profileId: profileId, data: data,
                                    reply: PromptRespondAckData.self, timeout: 60)
        if ack.status != "needs_confirmation" {
            timeline.setCardStatus(cardId: ack.card_id, status: ack.status)
        }
        return ack
    }

    // MARK: - Group chats (docs/group-chats.md)

    /// This instance's group chats.
    @Published public private(set) var groups: [GroupData] = []

    public func group(for key: String) -> GroupData? {
        groups.first { $0.key == key }
    }

    /// Groups whose members include at least two agents this phone knows.
    public var openableGroups: [GroupData] { groups }

    public func loadGroups() async {
        guard let result = try? await request(type: "groups.list", data: EmptyData(),
                                              reply: GroupsListData.self, timeout: 15) else { return }
        applyGroups(result.groups)
    }

    /// The open chat is a group that has since been deleted: nothing can be sent there, and it never turns
    /// into another chat by itself (the chat closes; docs/group-chats.md).
    public var activeGroupIsGone: Bool { GroupData.isKey(activeProfileId) && group(for: activeProfileId) == nil }

    /// Groups this phone is deleting itself: no news about those.
    private var deletingGroups: Set<String> = []

    /// Back to the remembered agent, once no chat shows the deleted group any more.
    private func leaveDeletedGroup() {
        guard activeGroupIsGone else { return }
        activeProfileId = savedHost?.activeProfileId ?? enabledProfiles.first?.profile_id ?? profiles.first?.profile_id ?? "default"
    }

    private func applyGroups(_ list: [GroupData]) {
        let open = group(for: activeProfileId)
        if groups != list { groups = list }
        if activeGroupIsGone {
            if !chatOpen {
                leaveDeletedGroup()
            } else if let open, !deletingGroups.contains(open.group_id) {
                news = "“\(open.name)” was deleted, so its chat closed."
            }
        }
        // Deleted groups: their chats go.
        let keys = Set(list.map(\.key))
        for gone in Set(timeline.entries.map(\.profileId)) where GroupData.isKey(gone) && !keys.contains(gone) {
            timeline.removeEntries(for: gone)
        }
        showUnsent()
        sendAllWaiting()
        cacheChanged()
    }

    @discardableResult
    public func createGroup(name: String, members: [String]) async throws -> GroupData {
        let made = try await request(type: "group.create", data: GroupCreateRequest(name: name, members: members),
                                     reply: GroupResult.self, timeout: 15).group
        applyGroups(groups.filter { $0.group_id != made.group_id } + [made])
        return made
    }

    @discardableResult
    public func updateGroup(_ groupId: String, name: String? = nil, members: [String]? = nil) async throws -> GroupData {
        let changed = try await request(type: "group.update",
                                        data: GroupUpdateRequest(group_id: groupId, name: name, members: members),
                                        reply: GroupResult.self, timeout: 15).group
        applyGroups(groups.map { $0.group_id == changed.group_id ? changed : $0 })
        return changed
    }

    /// @mentioning agents in a one-to-one chat (owner, 2026-11-20): the group of that agent and them
    /// (reused when one has exactly them), which starts with the chat's last few messages.
    @discardableResult
    public func startGroup(from profileId: String, with members: [String]) async throws -> GroupData {
        let started = try await request(type: "group.start",
                                        data: GroupStartRequest(from: reachable(profileId), members: members),
                                        reply: GroupStartResult.self, timeout: 20).group
        applyGroups(groups.filter { $0.group_id != started.group_id } + [started])
        return started
    }

    /// Each member's side of a group, from Hermes (model, title, context, tokens, cost).
    public func groupDetails(_ groupId: String) async throws -> GroupDetails {
        try await request(type: "group.details", data: GroupIdRequest(group_id: groupId),
                          reply: GroupDetails.self, timeout: 20)
    }

    public func deleteGroup(_ groupId: String) async throws {
        deletingGroups.insert(groupId)
        defer { deletingGroups.remove(groupId) }
        let key = groups.first { $0.group_id == groupId }?.key
        _ = try await request(type: "group.delete", data: GroupDeleteRequest(group_id: groupId),
                              reply: GroupIdResult.self, timeout: 15)
        if let key { deleteUnsent(in: key) }
        applyGroups(groups.filter { $0.group_id != groupId })
    }

    // MARK: - Skills (docs/skills.md)

    public func skills(for profileId: String) async throws -> [SkillInfo] {
        try await request(type: "skills.list", profileId: profileId, data: EmptyData(), reply: SkillsListData.self, timeout: 30).skills
    }

    /// Every skill across every agent, with the agents that have it.
    public func allSkills() async throws -> [SharedSkill] {
        try await request(type: "skills.all", data: EmptyData(), reply: SharedSkillsData.self, timeout: 60).skills
    }

    /// Gives `agents` a skill that `profileId` has.
    @discardableResult
    public func copySkill(_ name: String, from profileId: String, to agents: [String]) async throws -> SkillCopyResult {
        try await request(type: "skill.copy", profileId: profileId, data: SkillCopyRequest(name: name, to: agents),
                          reply: SkillCopyResult.self, timeout: 240)
    }

    // MARK: - Live calls (docs/live-calls.md)

    /// A live call's voice (GPT-Live), base64 16-bit 24 kHz mono, as it arrives.
    public var onLiveAudio: ((String) -> Void)?
    /// A live call's events: what was said, the agent working, the call closing.
    public var onLiveEvent: ((LiveEventData) -> Void)?

    public func liveEngines(for profileId: String) async throws -> LiveEngines {
        try await request(type: "live.engine.get", profileId: profileId, data: EmptyData(), reply: LiveEngines.self, timeout: 20)
    }

    /// Kept for this agent until changed (owner, 2026-11-22).
    @discardableResult
    public func setLiveEngine(_ engine: String, for profileId: String) async throws -> LiveEngines {
        try await request(type: "live.engine.set", profileId: profileId, data: LiveEngineRequest(engine: engine),
                          reply: LiveEngines.self, timeout: 20)
    }

    public func startLive(_ engine: String, for profileId: String) async throws -> LiveStartResult {
        try await request(type: "live.start", profileId: profileId, data: LiveEngineRequest(engine: engine),
                          reply: LiveStartResult.self, timeout: 45)
    }

    public func stopLive(for profileId: String) async {
        _ = try? await request(type: "live.stop", profileId: profileId, data: EmptyData(), reply: LiveStopResult.self, timeout: 15)
    }

    public func muteLive(_ muted: Bool, for profileId: String) async {
        _ = try? await request(type: "live.mute", profileId: profileId, data: LiveMuteRequest(muted: muted),
                               reply: LiveMuteResult.self, timeout: 15)
    }

    /// Fish Live 3's ask_agent tool: the agent's whole reply.
    public func askAgentLive(_ text: String, for profileId: String) async throws -> String {
        try await request(type: "live.ask", profileId: profileId, data: LiveAskRequest(text: text),
                          reply: LiveAskResult.self, timeout: 118).text
    }

    /// The microphone's sound for a live call (no reply, never stored).
    func sendLiveAudio(_ base64: String, profileId: String) {
        guard case .connected = state, let wsTask = webSocketTask, let instanceId = savedHost?.instanceId else { return }
        let envelope = addressed("live.audio", for: profileId, instanceId: instanceId, data: LiveAudioData(data: base64))
        Task { [weak self] in try? await self?.send(envelope, on: wsTask) }
    }

    // MARK: - Call model (docs/voice.md §3, "Speed")

    /// The faster model this agent answers calls with (Hermes' auxiliary.voice_chat); nil = its main model.
    public func callModel(for profileId: String) async throws -> CallModelData {
        try await request(type: "voice.call_model.get", profileId: profileId, data: EmptyData(),
                          reply: CallModelData.self, timeout: 20)
    }

    /// Sets it ("" model: calls use the agent's main model). Backed up on the instance first.
    @discardableResult
    public func setCallModel(_ model: String, provider: String, for profileId: String) async throws -> CallModelData {
        try await request(type: "voice.call_model.set", profileId: profileId,
                          data: CallModelData(model: model, provider: provider), reply: CallModelData.self, timeout: 30)
    }

    /// The models this agent falls back to when its main one fails (docs/backup-models.md).
    public func backupModels(for profileId: String) async throws -> BackupModelsData {
        try await request(type: "models.backups.get", profileId: profileId, data: EmptyData(),
                          reply: BackupModelsData.self, timeout: 20)
    }

    /// Replaces the list (in the agent's Hermes settings, backed up first); with `all`, every agent's.
    public func setBackupModels(_ backups: [BackupEntry], all: Bool, for profileId: String) async throws -> BackupModelsData {
        try await request(type: "models.backups.set", profileId: profileId,
                          data: BackupModelsRequest(backups: backups, all: all), reply: BackupModelsData.self, timeout: 30)
    }

    // MARK: - Vault (docs/vault.md, protocol.md §31)
    // Nothing here is kept: each answer goes to the Vault screen that asked, never to this phone's cache.

    /// Keeps what was entered when Hermes found the sign-in page somewhere else.
    func vaultDismissCheck(_ refs: [VaultRef]) async throws {
        _ = try await request(type: "vault.check.dismiss", data: VaultRefsRequest(refs: refs), reply: EmptyData.self, timeout: 30)
    }

    func vaultList() async throws -> VaultListData {
        try await request(type: "vault.list", data: EmptyData(), reply: VaultListData.self, timeout: 30)
    }

    /// The password itself: only when you tap Show or Copy.
    func vaultReveal(_ refs: [VaultRef]) async throws -> VaultSecret {
        try await request(type: "vault.reveal", data: VaultRefsRequest(refs: refs), reply: VaultSecret.self, timeout: 30)
    }

    func vaultSave(_ save: VaultSaveRequest) async throws -> VaultItem {
        try await request(type: "vault.save", data: save, reply: VaultSaveResult.self, timeout: 60).item
    }

    @discardableResult
    func vaultRemove(_ refs: [VaultRef]) async throws -> Int {
        try await request(type: "vault.remove", data: VaultRefsRequest(refs: refs), reply: VaultRemoveResult.self, timeout: 60).removed
    }

    // MARK: - MCP servers (docs/mcp.md)

    public func mcpServers() async throws -> [McpServer] {
        try await request(type: "mcp.all", data: EmptyData(), reply: McpServersData.self, timeout: 60).servers
    }

    public func mcpCatalog(_ query: String = "") async throws -> [McpCatalogEntry] {
        try await request(type: "mcp.catalog", data: McpQuery(query: query), reply: McpCatalogData.self, timeout: 30).entries
    }

    public func searchMcpRegistry(_ query: String) async throws -> [McpRegistryResult] {
        try await request(type: "mcp.registry.search", data: McpQuery(query: query), reply: McpRegistryData.self, timeout: 40).results
    }

    /// Adds a server for the chosen agents; the result says whether it answers or needs a sign-in.
    public func addMcpServer(_ add: McpAddRequest) async throws -> McpChangeResult {
        try await request(type: "mcp.add", data: add, reply: McpChangeResult.self, timeout: 240)
    }

    /// Gives `agents` a server `profileId` has (its keys and sign-in are copied on the Hermes instance).
    public func copyMcpServer(_ name: String, from profileId: String, to agents: [String]) async throws -> McpChangeResult {
        try await request(type: "mcp.copy", profileId: profileId, data: McpCopyRequest(name: name, to: agents),
                          reply: McpChangeResult.self, timeout: 120)
    }

    public func setMcpServer(_ name: String, enabled: Bool, for profileId: String) async throws {
        _ = try await request(type: "mcp.enable", profileId: profileId, data: McpEnableRequest(name: name, enabled: enabled),
                              reply: McpEnableResult.self, timeout: 60)
    }

    public func removeMcpServer(_ name: String, for profileId: String) async throws {
        _ = try await request(type: "mcp.remove", profileId: profileId, data: McpNameRequest(name: name),
                              reply: McpNameRequest.self, timeout: 60)
    }

    public func testMcpServer(_ name: String, for profileId: String) async throws -> McpTestResult {
        try await request(type: "mcp.test", profileId: profileId, data: McpNameRequest(name: name),
                          reply: McpTestResult.self, timeout: 120)
    }

    public func startMcpSignIn(_ name: String, for profileId: String, redirect: String,
                               shareWith: [String] = []) async throws -> McpSignIn {
        try await request(type: "mcp.signin.start", profileId: profileId,
                          data: McpSignInStart(name: name, redirect_uri: redirect, share_with: shareWith.isEmpty ? nil : shareWith),
                          reply: McpSignIn.self, timeout: 60)
    }

    public func finishMcpSignIn(_ flowId: String, callback: URL) async throws -> McpSignIn {
        try await request(type: "mcp.signin.finish", data: McpSignInFinish(flow_id: flowId, callback_url: callback.absoluteString),
                          reply: McpSignIn.self, timeout: 120)
    }

    public func cancelMcpSignIn(_ flowId: String) async {
        _ = try? await request(type: "mcp.signin.cancel", data: McpFlowRequest(flow_id: flowId), reply: McpCancelResult.self, timeout: 20)
    }

    public func skill(_ name: String, for profileId: String) async throws -> SkillDetail {
        try await request(type: "skill.get", profileId: profileId, data: SkillNameRequest(name: name), reply: SkillDetail.self, timeout: 20)
    }

    @discardableResult
    public func setSkill(_ name: String, enabled: Bool, for profileId: String) async throws -> SkillInfo {
        try await request(type: "skill.enable", profileId: profileId, data: SkillEnableRequest(name: name, enabled: enabled),
                          reply: SkillResult.self, timeout: 20).skill
    }

    public func searchSkills(_ query: String) async throws -> [CatalogSkill] {
        try await request(type: "skills.search", data: SkillSearchRequest(query: query), reply: SkillSearchResult.self, timeout: 60).results
    }

    public func scanSkill(_ identifier: String) async throws -> SkillScan {
        try await request(type: "skill.scan", data: SkillIdentifierRequest(identifier: identifier), reply: SkillScan.self, timeout: 120)
    }

    @discardableResult
    public func installSkill(_ identifier: String, for profileId: String) async throws -> SkillInfo {
        try await request(type: "skill.install", profileId: profileId, data: SkillIdentifierRequest(identifier: identifier),
                          reply: SkillResult.self, timeout: 180).skill
    }

    public func removeSkill(_ name: String, for profileId: String) async throws {
        _ = try await request(type: "skill.remove", profileId: profileId, data: SkillNameRequest(name: name),
                              reply: SkillRemoveResult.self, timeout: 120)
    }

    public func draftSkill(_ description: String) async throws -> SkillDraft {
        try await request(type: "skill.draft", data: SkillDraftRequest(description: description), reply: SkillDraft.self, timeout: 120)
    }

    /// `base`: the version an edit started from. When the file has changed since, the plugin saves nothing
    /// (`SKILL_CHANGED`); one that doesn't know it yet saves as before.
    @discardableResult
    public func saveSkill(content: String, name: String?, category: String?, create: Bool, for profileId: String,
                          base: String? = nil) async throws -> SkillInfo {
        try await request(type: "skill.save", profileId: profileId,
                          data: SkillSaveRequest(name: name, content: content, category: category, create: create,
                                                 base: base.map(SkillDocument.fingerprint)),
                          reply: SkillResult.self, timeout: 30).skill
    }

    // MARK: - Analytics (docs/analytics.md)

    /// Usage and spend for the last `days` (1, 7 or 30), for every agent or one.
    public func analytics(days: Int, profileId: String? = nil) async throws -> AnalyticsReport {
        try await request(type: "analytics.get",
                          data: AnalyticsRequest(days: days, profile_id: profileId.map(ChatKey.agent(of:))),
                          reply: AnalyticsReport.self, timeout: 45)
    }

    // MARK: - Delegation (docs/delegation.md)

    /// Stops one piece of delegated work on a Delegated card, or (nil) everything still running on it.
    @discardableResult
    public func stopHelpers(profileId: String, seq: Int, helperId: String?) async throws -> [String] {
        try await request(type: "delegation.stop", profileId: profileId,
                          data: DelegationStopRequest(seq: seq, helper_id: helperId),
                          reply: DelegationStopData.self, timeout: 15).stopped
    }

    /// An agent's name from its profile id (the id itself when it isn't known here).
    public func agentName(_ profileId: String) -> String {
        let agent = ChatKey.agent(of: profileId)
        return profiles.first { $0.profile_id == agent }?.name ?? agent
    }

    // MARK: - Older messages (docs/chat-history.md)

    /// Whether scrolling to the top of an agent's chat can load more from the host.
    public func canLoadOlder(_ profileId: String) -> Bool {
        guard case .connected = state else { return false }
        return !timeline.completeProfiles.contains(profileId) && newChats[profileId] == nil
    }

    /// Fetches and shows the page of messages before the oldest one shown.
    public func loadOlderMessages(_ profileId: String) async {
        guard let page = await fetchOlderPage(profileId) else { return }
        applyOlderPage(page, for: profileId)
    }

    /// Fetches the page before the oldest message shown, without showing it yet (the chat
    /// screen waits until the reader's finger is off the screen). Nil if that failed.
    public func fetchOlderPage(_ profileId: String) async -> HistoryPageData? {
        guard canLoadOlder(profileId), !loadingOlder.contains(profileId) else { return nil }
        loadingOlder.insert(profileId)
        defer { loadingOlder.remove(profileId) }
        return try? await request(
            type: "history.fetch", profileId: profileId,
            data: HistoryFetchData(before_seq: timeline.oldestSeq(for: profileId), limit: 100),
            reply: HistoryPageData.self, timeout: 20)
    }

    public func applyOlderPage(_ page: HistoryPageData, for profileId: String) {
        applyPage(page.messages, hasMore: page.has_more, for: profileId)
    }

    private func applyPage(_ messages: [ChatMessageData], hasMore: Bool, for profileId: String, moves: Bool = true) {
        timeline.applyPage(profileId: profileId, messages: messages, hasMore: hasMore, moves: moves)
        for id in messages.compactMap(\.client_id) { confirm(id) }
    }

    /// A fresh session for the next connection, pinned to `pin`; the previous one is released.
    private func connectionSession(pin: String?) -> URLSession {
        currentSession?.invalidateAndCancel()
        let session = sessionFactory(pin)
        currentSession = session
        return session
    }

    /// With TLS required, only encrypted addresses are ever tried.
    private func usable(_ endpoints: [String]) -> [String] {
        requireTLS ? endpoints.filter { $0.lowercased().hasPrefix("wss://") } : endpoints
    }

    private var isBusy: Bool {
        switch state {
        case .probing, .pairing, .connecting, .connected:
            return true
        default:
            return false
        }
    }

    public func handlePairingPayload(_ payload: String) {
        // lekora-pair://pair?token=<tok>&instance_id=<id>&endpoints=<csv>&fp=<cert fingerprint>
        let link: PairingLink
        do {
            link = try PairingLink.parse(payload, requireTLS: requireTLS)
        } catch {
            state = .error(error.localizedDescription)
            return
        }

        // Ignore a repeat tap while a pairing attempt is already running (the token is single-use).
        switch state {
        case .probing, .pairing, .connecting:
            return
        default:
            break
        }

        triedCode = payload
        Task {
            await self.pairAndConnect(
                pairingToken: link.token,
                instanceId: link.instanceId,
                candidateEndpoints: link.endpoints,
                certPin: link.certPin
            )
        }
    }

    // MARK: - Pairing & Connection Flow
    public func pairAndConnect(pairingToken: String, instanceId: String, candidateEndpoints: [String],
                               certPin: String? = nil) async {
        // A new pairing replaces whatever this phone was connected to before, and starts
        // from the host's copy of the chats.
        closeSocket()
        if let old = savedHost {
            cacheStore?.delete(instanceId: old.instanceId)
            if old.instanceId != instanceId { SavedHost.clear(instanceId: old.instanceId, from: keychain) }
            savedHost = nil
        }
        cacheStore?.delete(instanceId: instanceId)
        resetSessionData()
        // Your own address: typed in setup just now, or kept from this instance's pairing before.
        let own = ownAddress?.endpoint(like: candidateEndpoints)
            ?? SavedHost.load(instanceId: instanceId, from: keychain)?.ownEndpoint
        let candidateEndpoints = SavedHost.orderedEndpoints(preferred: nil, [own].compactMap { $0 }, candidateEndpoints)
        state = .probing
        do {
            if requireTLS, certPin == nil {
                throw PairingLink.ParseError.notEncrypted
            }
            let session = connectionSession(pin: certPin)
            let probeResult = try await RouteProber(session: session).probeFastest(endpoints: usable(candidateEndpoints))
            self.activeURL = probeResult.winningURL

            state = .pairing
            let wsTask = openSocket(to: probeResult.winningURL, session: session)

            let pairReq = Envelope(
                type: "pair.request",
                instance_id: instanceId,
                data: PairRequestData(
                    pairing_token: pairingToken,
                    device_name: DeviceName.current,
                    client_version: "1.0.0"
                )
            )
            try await send(pairReq, on: wsTask)

            let response = try await receiveReply(PairResponseData.self, on: wsTask)
            guard response.status == "ok" else {
                state = .error(Self.pairingRefused)
                return
            }

            let host = SavedHost(
                instanceId: instanceId,
                instanceName: response.instance_name,
                deviceId: response.device_id,
                deviceToken: response.device_token,
                endpoints: usable(SavedHost.orderedEndpoints(
                    preferred: own.flatMap(URL.init(string:)), [probeResult.winningURL.absoluteString], response.endpoints,
                    candidateEndpoints)),
                certPin: certPin,
                setupDone: false,
                ownEndpoint: own
            )
            try host.save(to: keychain)
            savedHost = host
            triedCode = nil
            onPaired?(self)
            restoreUnsent(for: host)  // the same instance paired again: what was waiting still goes

            await completeSessionHandshake(wsTask: wsTask, host: host)
        } catch {
            closeSocket()
            state = .error(error.localizedDescription)
        }
    }

    /// When the last reconnect attempt failed, and how long to wait before the next one.
    private var lastFailedAttempt: Date?
    /// When this connection was first lost (cleared once connected).
    private var offlineSince: Date?

    /// Reconnecting was tried since the connection was lost, and didn't work.
    public var lastTryFailed: Bool { offlineSince != nil }

    /// Time to try again: every 5 s for the first two minutes offline (a gateway restart takes
    /// seconds), then every 30 s.
    public var retryDue: Bool {
        guard let failed = lastFailedAttempt else { return true }
        let offlineFor = Date().timeIntervalSince(offlineSince ?? failed)
        return Date().timeIntervalSince(failed) >= (offlineFor < 120 ? 5 : 30)
    }
    var minimumRetryInterval: TimeInterval = 2
    /// How long opening the connection and the answer to `hello` may take: twice what finding a route gets.
    var helloTimeout: TimeInterval = 30

    /// This try didn't work: the next one waits (`retryDue`), whatever asks for it.
    private func tryFailed() {
        lastFailedAttempt = Date()
        if offlineSince == nil { offlineSince = Date() }
    }

    private static func cantReach(_ name: String) -> String {
        "Can't reach \(name) right now. Check that the machine Hermes runs on is on, and that this iPhone is on the same network or Tailscale."
    }

    /// Reconnects to the saved host, if there is one. Safe to call repeatedly: does
    /// nothing while a connection attempt is running or already connected.
    public func resumeSavedSession() async {
        guard let host = savedHost else { return }
        guard !isBusy, !isForgetting else { return }
        // A safety net: never hammer a computer that just refused, whatever asks to retry.
        if let failed = lastFailedAttempt, Date().timeIntervalSince(failed) < minimumRetryInterval { return }

        state = .probing
        do {
            let session = connectionSession(pin: host.certPin)
            let probeResult = try await RouteProber(session: session).probeFastest(endpoints: usable(host.endpoints))
            self.activeURL = probeResult.winningURL

            state = .connecting
            let wsTask = openSocket(to: probeResult.winningURL, session: session)
            await completeSessionHandshake(wsTask: wsTask, host: host)
        } catch RouteProberError.certificateMismatch {
            closeSocket()
            tryFailed()
            pairingProblem = true
            state = .error(RouteProberError.certificateMismatch.localizedDescription)
        } catch {
            closeSocket()
            tryFailed()
            state = .error(Self.cantReach(host.instanceName))
        }
    }

    /// Setup, Reconnecting and Hermes Instances know these by their words.
    nonisolated static let pairingRefused = "Your Hermes instance didn't accept the pairing. Make a new code and try again."
    nonisolated static let connectionRefused = "Your Hermes instance didn't accept the connection."

    private func completeSessionHandshake(wsTask: URLSessionWebSocketTask, host: SavedHost) async {
        let started = Date()
        let limit = helloTimeout
        let giveUp = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
            guard !Task.isCancelled, let self, self.webSocketTask === wsTask else { return }
            wsTask.cancel()  // what waits for the answer below fails now
        }
        defer { giveUp.cancel() }
        do {
            // On a fresh launch currentSeq is 0, so the host replays the conversation;
            // after a dropped connection it is the last seq seen, so only new messages come.
            var hello = HelloData(
                device_id: host.deviceId,
                device_token: host.deviceToken,
                last_seq: currentSeq,
                since_rev: currentRev,
                client_version: "1.0.0",
                proto_version: 1
            )
            hello.multi_chat = true  // messages are routed by chat
            let helloEnvelope = Envelope(type: "hello", instance_id: host.instanceId, data: hello)
            try await send(helloEnvelope, on: wsTask)

            let ack = try await receiveReply(HelloAckData.self, on: wsTask)
            guard ack.status == "ok" else {
                closeSocket()
                tryFailed()
                pairingProblem = true
                state = .error(Self.connectionRefused)
                return
            }

            self.profiles = ack.profiles
            agentListArrived(changing: ack.profile_op_running)
            applyInstanceName(ack.instance_name)
            applyEndpoints(ack.endpoints)
            connectedVia = activeURL?.absoluteString
            userName = ack.user_name
            reconcileProfileChoice()
            // Live bubbles from before the reconnect are previews; the replay is the truth.
            timeline.dropUnfinishedReplies()
            // Agents deleted while this phone was away.
            let current = Set(ack.profiles.map(\.profile_id))
            for gone in Set(timeline.entries.map { ChatKey.agent(of: $0.profileId) }).subtracting(current)
            where !GroupData.isKey(gone) {
                timeline.removeEntries(agent: gone)  // a group's chat is checked when the groups arrive
            }
            takeLiveChats(ack.chats)
            beginCatchUp(ack)  // the missed messages follow; `currentRev` moves once they're all here
            let unsentReading = mergeReadMarkers(ack.read, chats: ack.chats)
            if let settings = ack.status_updates, settings != statusUpdates {
                statusUpdates = settings
                cacheChanged()
            }
            if let allowed = ack.continuity_allowed { continuityAllowed = allowed }
            fillsInTimes = ack.message_times == true
            hasVault = ack.vault == true
            hasKeys = ack.keys == true
            hasSetup = ack.setup == true
            setupAgentsAsOf = -1  // Hermes may have changed meanwhile: asked again when a chat opens
            if !hasSetup { finishSetup() }  // an older plugin: straight to choosing agents
            hasPrivate = ack.private != nil
            restartArrived(ack)
            agentActivity = [:]
            let activeName = activeProfile?.name ?? ack.profiles.first?.name ?? "Hermes Agent"
            state = .connected(instanceName: ack.instance_name, profileName: activeName)
            pairingProblem = false
            offlineSince = nil

            startHeartbeat()
            startReceiveLoop(wsTask: wsTask)
            connections += 1
            for (key, seq) in unsentReading { sendRead(profileId: key, seq: seq) }  // read while offline
            sendCallState()
            if let rev = ack.rev {
                // What's waiting goes once the missed messages are here (`caughtUp`).
                if !resendSafe { Task { await self.askWhetherCaughtUp(rev: rev, on: wsTask) } }
            } else {
                settleUnconfirmed()
            }
            markActiveChatRead()
            cacheChanged()  // the agent list and change number may be new
            Task { await self.loadGroups() }
            projectsUnknown = false  // the plugin may have been updated meanwhile
            Task { await self.loadProjects() }
        } catch let hostError as HostError where hostError.meansCredentialsInvalid {
            // The host no longer knows this phone: forget it so the wizard shows.
            forgetLocally()
            state = .error("This iPhone is no longer paired with \(host.instanceName). Run the pair command on the machine Hermes runs on and scan the new code.")
        } catch {
            closeSocket()
            tryFailed()
            let noAnswer = Date().timeIntervalSince(started) >= limit
            state = .error(noAnswer ? Self.cantReach(host.instanceName) : error.localizedDescription)
        }
    }

    public enum ForgetOutcome: Equatable {
        /// The host revoked this phone (or had already), so nothing is left behind.
        case removedFromHost
        /// Forgotten on the phone only; the host still lists it until revoked there.
        case hostUnreachable
    }

    /// "Forget Host": asks the host to revoke this phone, then clears the saved host
    /// and returns to the setup wizard. The phone forgets the host even when the host
    /// can't be reached; the setup screen then says how to clean up on the host.
    @discardableResult
    public func forgetHost() async -> ForgetOutcome {
        guard let host = savedHost, !isForgetting else { return .removedFromHost }
        isForgetting = true
        defer { isForgetting = false }

        // Stop the chat socket first so nothing else arrives while forgetting.
        closeSocket()
        let preferred = activeURL.map { [$0.absoluteString] } ?? []
        let outcome = await requestUnpair(host: host, endpoints: SavedHost.orderedEndpoints(preferred: nil, preferred, host.endpoints))

        forgetLocally()
        delivery.deleteEverything(instanceId: host.instanceId)  // the user was asked (docs/message-delivery.md)
        ProjectUploads.shared.forget(instanceId: host.instanceId)  // what was still on its way into a project
        if outcome == .hostUnreachable {
            state = .error("This iPhone forgot \(host.instanceName), but couldn't reach it to remove this iPhone from its list. On the machine Hermes runs on, `hermes lekora devices` can revoke it.")
        }
        return outcome
    }

    /// True while Forget Host is talking to the host.
    @Published public private(set) var isForgetting = false

    /// Sends `device.unpair` on its own short-lived socket. Never throws: any failure
    /// other than "already revoked" counts as unreachable.
    private func requestUnpair(host: SavedHost, endpoints: [String]) async -> ForgetOutcome {
        var unpairSocket: URLSessionWebSocketTask?
        let session = sessionFactory(host.certPin)  // its own pinned session
        defer {
            unpairSocket?.cancel(with: .normalClosure, reason: nil)
            session.invalidateAndCancel()
        }
        do {
            let route = try await RouteProber(session: session).probeFastest(endpoints: usable(endpoints), timeoutSeconds: 10)
            let wsTask = session.webSocketTask(with: route.winningURL)
            unpairSocket = wsTask
            wsTask.resume()

            let request = Envelope(
                type: "device.unpair",
                instance_id: host.instanceId,
                data: DeviceUnpairData(device_id: host.deviceId, device_token: host.deviceToken)
            )
            try await send(request, on: wsTask)
            _ = try await withTimeout(seconds: 3) {
                try await self.receiveReply(DeviceUnpairAckData.self, on: wsTask)
            }
            return .removedFromHost
        } catch let hostError as HostError where hostError.meansCredentialsInvalid {
            return .removedFromHost  // already revoked on the host
        } catch {
            return .hostUnreachable
        }
    }

    private func withTimeout<T: Sendable>(seconds: Double, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw RouteProberError.timeout
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw RouteProberError.timeout }
            return first
        }
    }

    /// Clears the saved host and everything shown for it, without contacting the host.
    private func forgetLocally() {
        closeSocket()
        if let host = savedHost {
            cacheStore?.delete(instanceId: host.instanceId)
            SavedHost.clear(instanceId: host.instanceId, from: keychain)
            // This phone's copies of its files (`localFileURL`) and artifact pictures. Never the folder they're all in.
            let folder = host.instanceId.replacingOccurrences(of: "/", with: "_")
            if !["", ".", ".."].contains(folder) {
                try? FileManager.default.removeItem(at: fileCacheRoot.appendingPathComponent(folder, isDirectory: true))
            }
            #if canImport(UIKit)
            ArtifactPreviews.shared.forget(instanceId: host.instanceId)
            FilePictures.shared.forget(instanceId: host.instanceId)
            #endif
        }
        savedHost = nil
        resetSessionData()
        state = .disconnected
    }

    private func setActivity(_ profileId: String, active: Bool, status: String?) {
        guard active else {
            agentActivity[profileId] = nil
            if liveChats[profileId]?.working == true { liveChats[profileId]?.working = false }
            return
        }
        // Keep when it started working, so the phone can show "· 12 min".
        let since = agentActivity[profileId]?.since ?? Date()
        let activity = AgentActivity(status: status, since: since, token: UUID())
        agentActivity[profileId] = activity
        let timeout = activityTimeout
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            // Only clear if no newer ping arrived in the meantime.
            if self?.agentActivity[profileId]?.token == activity.token {
                self?.agentActivity[profileId] = nil
            }
        }
    }

    private func resetSessionData() {
        cacheSaveTask?.cancel()
        cacheSaveTask = nil
        savingLogins = []
        agentActivity = [:]
        // Only here: what was waiting stays on disk, for when this instance is paired again.
        draftSaveTask?.cancel()
        draftSaveTask = nil
        outbox = []
        unsentUnread = false
        oldQueueTaken = false
        uploadProgress = [:]
        drafts = [:]
        draftAttachments = [:]
        draftRecordings = [:]
        catchUp = nil
        heldMessages = []
        timeline = ChatTimeline()
        profiles = []
        currentSeq = 0
        currentRev = 0
        readMarkers = [:]
        hostTracksRead = false
        statusUpdates = [:]
        hasVault = false
        hasPrivate = false
        privateStore?.connectionLost()
        hasKeys = false
        hasSetup = false
        setupAgents = [:]
        setupPages = SetupModel(gateway: self)
        hermesBoot = nil
        endRestart()
        restartWanted = false
        projects = nil
        hasMultipleChats = false
        liveChats = [:]
        newChats = [:]
        currentChat = [:]
        deletingSessions = []
        activeProfileId = "default"
        setupDraft = nil
        lateAgents = []
    }

    // MARK: - Agents (profiles)

    /// Keeps the choice in step with the host's current profiles: agents that aren't listed
    /// don't show, picks the only agent automatically, and keeps a valid active agent. An open group
    /// stays open: whether it still exists is for the list of groups to say (`applyGroups`), and that arrives
    /// after the agents on a reconnect.
    private func reconcileProfileChoice() {
        guard var host = savedHost else { return }
        let available = profiles.map(\.profile_id)
        let hadAgents = !(host.enabledProfileIds ?? []).isEmpty
        // Not listed now, but possibly back soon (the instance lists only Default while Hermes can't route to
        // the others): still the user's choice. Only deleting one on this phone takes it out.
        let missing = (host.enabledProfileIds ?? []).filter { !available.contains($0) }

        if let chosen = host.enabledProfileIds {
            host.enabledProfileIds = available.filter { chosen.contains($0) }
        } else if available.count == 1 {
            host.enabledProfileIds = available  // nothing to choose
        }
        // An agent whose Create lost its answer turned up after all: on, as any agent made here.
        for late in lateAgents where available.contains(late) {
            lateAgents.remove(late)
            setupDraft?.selected.insert(late)
            news = "\(agentName(late)) is ready."
            if let on = host.enabledProfileIds, !on.isEmpty { host.enabledProfileIds = available.filter { on.contains($0) || $0 == late } }
        }
        // The last agent that was on is gone: another takes its place, rather than back to setup.
        if hadAgents, host.enabledProfileIds?.isEmpty == true, let next = Self.standIn(among: available) {
            host.enabledProfileIds = [next]
            if !deletingQuietly { news = Self.standInWords(agentName(next)) }
        }
        let enabled = host.enabledProfileIds ?? []
        let remembered = host.activeProfileId.flatMap { enabled.contains($0) ? $0 : nil } ?? enabled.first
        host.activeProfileId = remembered  // never a group
        if host.enabledProfileIds != nil { host.enabledProfileIds = enabled + missing }
        if !GroupData.isKey(activeProfileId) {
            let next = remembered ?? available.first ?? "default"
            if activeAgentId != next { activeProfileId = next }  // else its open chat stays
        }
        persistProfileChoice(host)
    }

    /// The agent switched on when none is left: Hermes' default one, else the first.
    nonisolated static func standIn(among ids: [String]) -> String? { ids.contains("default") ? "default" : ids.first }

    nonisolated static func standInWords(_ name: String) -> String { "\(name) is on now, so this iPhone still has an agent." }

    /// Sets which agents this phone uses (host order is kept). Ignores unknown ids;
    /// an empty choice is not allowed.
    public func chooseProfiles(_ ids: [String]) {
        guard var host = savedHost else { return }
        let chosen = profiles.map(\.profile_id).filter { ids.contains($0) }
        guard !chosen.isEmpty else { return }
        let missing = (host.enabledProfileIds ?? []).filter { id in !profiles.contains { $0.profile_id == id } }
        host.enabledProfileIds = chosen + missing
        if GroupData.isKey(activeProfileId) {
            // An open group stays open; the agent to come back to must still be on.
            if !chosen.contains(host.activeProfileId ?? "") { host.activeProfileId = chosen[0] }
        } else {
            if !chosen.contains(activeAgentId) { activeProfileId = chosen[0] }
            host.activeProfileId = activeAgentId
        }
        setupDraft = nil
        persistProfileChoice(host)
    }

    /// Shows another chosen agent's conversation (or a group's); new messages go to it.
    public func switchToProfile(_ id: String) {
        if GroupData.isKey(id) {
            // A group isn't remembered as the chat to reopen: the agents list is.
            guard groups.contains(where: { $0.key == id }) else { return }
            activeProfileId = id
            markActiveChatRead()
            return
        }
        let agent = ChatKey.agent(of: id)
        guard var host = savedHost, enabledProfiles.contains(where: { $0.profile_id == agent }) else { return }
        activeProfileId = reachable(id)
        host.activeProfileId = agent
        persistProfileChoice(host)
        markActiveChatRead()
        // A chat none of whose messages are on this phone: its newest ones.
        if ChatKey(activeProfileId).isExtra, canLoadOlder(activeProfileId), timeline.newestSeq(for: activeProfileId) == nil {
            let chat = activeProfileId
            Task { [weak self] in await self?.loadOlderMessages(chat) }
        }
    }

    /// Opens the chat the user picked. Search and All Chats show every agent on the instance, also one that's
    /// off on this iPhone: it's switched on, and says so. Otherwise the chat would open on another agent.
    public func openAgent(_ id: String) {
        let agent = ChatKey.agent(of: id)
        if !GroupData.isKey(agent), savedHost != nil, profiles.contains(where: { $0.profile_id == agent }),
           !enabledProfiles.contains(where: { $0.profile_id == agent }) {
            chooseProfiles(enabledProfiles.map(\.profile_id) + [agent])
            news = "\(agentName(agent)) was off on this iPhone. It's on now."
        }
        switchToProfile(id)
    }

    /// New agent list from the host (another phone created or deleted one).
    private func applyProfiles(_ newProfiles: [ProfileData]) {
        let removed = Set(profiles.map(\.profile_id)).subtracting(newProfiles.map(\.profile_id))
        profiles = newProfiles
        for id in removed {
            timeline.removeEntries(agent: id)
            readMarkers = readMarkers.filter { ChatKey.agent(of: $0.key) != id }
            liveChats = liveChats.filter { $0.value.profile_id != id }
        }
        reconcileProfileChoice()
        showUnsent()
        sendAllWaiting()
    }

    // MARK: Creating and deleting agents (docs/agent-lifecycle.md)

    /// How long the instance may take: each hermes command gets 180 s there (`CLI_TIMEOUT_SECONDS`), one to
    /// create, two to delete (the backup, then the delete). The phone waits a little longer than that.
    nonisolated static let createWait: Double = 200
    nonisolated static let deleteWait: Double = 400
    /// After a lost answer: how long to wait for the agent list to settle it, when the instance can't say
    /// whether it's still working on it.
    var agentCheckWait: TimeInterval = 60

    /// A create or delete lost its answer (the connection dropped, or time ran out); the agent list will tell.
    @Published public private(set) var checkingAgents = false
    /// Counts the agent lists the instance sent, and whether it was still creating or deleting one then
    /// (nil: an older plugin, which doesn't say).
    private var agentLists = 0
    private var agentsChanging: Bool?
    /// Agents whose Create lost its answer and that weren't there yet when Lekora stopped waiting.
    private var lateAgents: Set<String> = []
    private var deletingQuietly = false

    /// Why a create or delete isn't confirmed: it didn't happen, or the phone can't tell yet.
    public nonisolated static let agentNotDone = "AGENT_NOT_DONE"
    public nonisolated static let agentUnsure = "AGENT_UNSURE"

    private func agentListArrived(changing: Bool?) {
        agentLists += 1
        agentsChanging = changing
    }

    private enum ListAnswer { case yes, no, unsure }

    /// Waits for the instance's agent list to say whether a change went through.
    private func agentListSays(until deadline: Date, _ happened: () -> Bool) async -> ListAnswer {
        let before = agentLists
        var seen = agentLists, wasConnected = false, quietSince = Date()
        while savedHost != nil, !Task.isCancelled {
            var connected = false
            if case .connected = state { connected = true }
            if connected, agentsChanging != true {
                if happened() { return .yes }
                if agentLists > before, agentsChanging == false { return .no }
            }
            if seen != agentLists || wasConnected != connected {
                (seen, wasConnected, quietSince) = (agentLists, connected, Date())
            }
            let limit = connected && agentsChanging == true ? deadline : quietSince.addingTimeInterval(agentCheckWait)
            if Date() >= limit { return .unsure }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return .unsure
    }

    /// Asks for an agent to be created or deleted. nil: the answer was lost, but the agent list shows it's done.
    private func changeAgents<T: Codable, R: Codable>(type: String, data: T, reply: R.Type, wait: Double, name: String,
                                                      verb: String, happened: () -> Bool) async throws -> R? {
        guard case .connected = state else {
            throw HostError(code: "DISCONNECTED", reason: "Not connected to the Hermes instance.")
        }
        let deadline = Date().addingTimeInterval(wait)
        do {
            return try await request(type: type, data: data, reply: reply, timeout: wait)
        } catch let refusal as HostError where refusal.code != "DISCONNECTED" && refusal.code != "TIMEOUT" {
            throw refusal
        } catch {
            checkingAgents = true
            defer { checkingAgents = false }
            let instance = savedHost?.instanceName ?? "your Hermes instance"
            switch await agentListSays(until: deadline, happened) {
            case .yes: return nil
            case .no:
                throw HostError(code: Self.agentNotDone,
                                reason: "The connection was lost for a moment, and \(name) wasn't \(verb). You can try again.")
            case .unsure:
                throw HostError(code: Self.agentUnsure,
                                reason: "The connection was lost before \(instance) could say whether \(name) was \(verb). It may still be working on it: look at your agents again in a few minutes.")
            }
        }
    }

    /// Creates an agent on the host (a clone of the default agent's settings). If this phone
    /// already has a choice, the new agent is switched on and becomes the current chat.
    @discardableResult
    public func createProfile(name: String, description: String? = nil) async throws -> ProfileData {
        let trimmed = description?.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = ProfileNaming.id(for: name)
        let had = profiles.contains { $0.profile_id == id }
        let shown = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let created: ProfileData
        do {
            let ack = try await changeAgents(
                type: "profile.create",
                data: ProfileCreateData(name: name, description: (trimmed?.isEmpty ?? true) ? nil : trimmed),
                reply: ProfileCreateAckData.self, wait: Self.createWait, name: shown, verb: "created",
                happened: { !had && profiles.contains { $0.profile_id == id } })
            guard let made = ack?.profile ?? profiles.first(where: { $0.profile_id == id }) else {
                throw HostError(code: Self.agentUnsure, reason: "\(shown) was created, but isn't in the list yet.")
            }
            created = made
        } catch let unsure as HostError where unsure.code == Self.agentUnsure {
            if !had { lateAgents.insert(id) }  // switched on if it turns up after all
            throw unsure
        }
        if !profiles.contains(where: { $0.profile_id == created.profile_id }) {
            profiles.append(created)
        }
        if let enabled = savedHost?.enabledProfileIds, !enabled.isEmpty {
            chooseProfiles(enabled + [created.profile_id])
            switchToProfile(created.profile_id)
        }
        return created
    }

    /// Deletes an agent on the host. The host backs it up first and refuses `default`.
    /// `quietly`: the caller says itself which agent was switched on when none was left (else it's `news`).
    @discardableResult
    public func deleteProfile(_ profileId: String, quietly: Bool = false) async throws -> DeletedAgent {
        deletingQuietly = quietly
        defer { deletingQuietly = false }
        let wasOnlyOne = enabledProfiles.map(\.profile_id) == [profileId]
        let ack = try await changeAgents(
            type: "profile.delete",
            data: ProfileDeleteData(profile_id: profileId, confirm: profileId),
            reply: ProfileDeleteAckData.self, wait: Self.deleteWait, name: agentName(profileId), verb: "deleted",
            happened: { !profiles.contains { $0.profile_id == profileId } })
        deleteUnsent(in: profileId)
        applyProfiles(profiles.filter { $0.profile_id != profileId })
        if var host = savedHost, host.enabledProfileIds?.contains(profileId) == true {
            host.enabledProfileIds?.removeAll { $0 == profileId }
            persistProfileChoice(host)
        }
        return DeletedAgent(backup: ack?.backup, turnedOn: wasOnlyOne ? enabledProfiles.first : nil)
    }

    /// An agent that was deleted: where its backup is on the instance (nil when that answer was lost; without
    /// a backup nothing is deleted), and the agent switched on because it was the only one.
    public struct DeletedAgent: Equatable, Sendable {
        public let backup: String?
        public let turnedOn: ProfileData?
    }

    /// Sent now or not at all: nothing here is queued, logged or written down (Keys relies on that, Views/Keys).
    func request<T: Codable, R: Codable>(type: String, profileId: String? = nil, data: T,
                                                 reply: R.Type, timeout: Double) async throws -> R {
        guard case .connected = state, let wsTask = webSocketTask, let instanceId = savedHost?.instanceId else {
            throw HostError(code: "DISCONNECTED", reason: "Not connected to the Hermes instance.")
        }
        // A chat not made yet has nothing to ask about. (The call engine is the agent's, so that goes without it.)
        if let profileId, Self.saysWhichChat(type), newChats[profileId] != nil,
           !type.hasPrefix("live.engine."), !Self.beforeFirstMessage(type) {
            throw HostError(code: "UNKNOWN_CHAT", reason: "Send a message in this chat first.")
        }
        let envelope = addressed(type, for: profileId, instanceId: instanceId, data: data)
        let raw = try await answer(to: envelope, on: wsTask, timeout: timeout)
        return try JSONDecoder().decode(Envelope<R>.self, from: raw).data
    }

    // MARK: - Private (docs/private-chats-wire.md)

    private var privateStore: PrivateClient?
    /// This iPhone's keys for private chats: iCloud Keychain (tests set their own).
    var privatePhoneKeys: any PrivatePhoneKeyStore = KeychainPrivatePhoneKeys()
    /// Private requests on their way.
    private var privateRequests: Set<String> = []

    /// This instance's private side, held in memory only; made the first time it's asked for.
    var privateClient: PrivateClient {
        if let privateStore { return privateStore }
        let made = PrivateClient(transport: GatewayPrivateTransport(self))
        privateStore = made
        return made
    }

    /// One `private.*` request. Like `request`: sent now or not at all, and nothing of it is kept or logged.
    fileprivate func privateRequest<T: Codable, R: Codable>(type: String, data: T, reply: R.Type,
                                                            timeout: Double) async throws -> R {
        guard case .connected = state, let wsTask = webSocketTask, let instanceId = savedHost?.instanceId else {
            throw PrivateError.disconnected
        }
        let envelope = Envelope(type: type, instance_id: instanceId, data: data)
        privateRequests.insert(envelope.id)
        defer { privateRequests.remove(envelope.id) }
        let raw: Data
        do {
            raw = try await answer(to: envelope, on: wsTask, timeout: timeout)
        } catch let error as HostError {
            throw PrivateError(code: error.code, reason: error.reason)
        } catch {
            throw PrivateError.disconnected
        }
        // Never a decoding error's own words: they can quote what was read.
        if (try? JSONDecoder().decode(EnvelopeHeader.self, from: raw))?.type == "error" {
            guard let refusal = try? JSONDecoder().decode(Envelope<PrivateRefusal>.self, from: raw).data else {
                throw PrivateError.badAnswer
            }
            throw PrivateError(code: refusal.code, reason: refusal.reason, waitSeconds: refusal.wait_seconds,
                               triesLeft: refusal.tries_left)
        }
        guard let result = try? JSONDecoder().decode(Envelope<R>.self, from: raw) else { throw PrivateError.badAnswer }
        return result.data
    }

    /// Sends the envelope and waits for the frame with its id.
    private func answer<T: Codable>(to envelope: Envelope<T>, on wsTask: URLSessionWebSocketTask,
                                    timeout: Double) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            pendingReplies[envelope.id] = continuation
            Task { [weak self] in
                do {
                    try await self?.send(envelope, on: wsTask)
                } catch {
                    self?.resolvePending(envelope.id, .failure(error))
                }
            }
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self?.resolvePending(envelope.id, .failure(HostError(code: "TIMEOUT", reason: "Your Hermes instance didn't answer in time.")))
            }
        }
    }

    private func resolvePending(_ id: String, _ result: Result<Data, Error>) {
        pendingReplies.removeValue(forKey: id)?.resume(with: result)
    }

    private func persistProfileChoice(_ host: SavedHost) {
        try? host.saveProfileChoice(to: keychain)
        savedHost = host
    }

    // MARK: - Socket helpers
    private func openSocket(to url: URL, session: URLSession) -> URLSessionWebSocketTask {
        privateStore?.connectionLost()  // a new connection starts locked
        let wsTask = session.webSocketTask(with: url)
        webSocketTask = wsTask
        wsTask.resume()
        return wsTask
    }

    private func send<T: Codable>(_ envelope: Envelope<T>, on wsTask: URLSessionWebSocketTask) async throws {
        let data = try JSONEncoder().encode(envelope)
        guard let string = String(data: data, encoding: .utf8) else {
            throw HostError(code: "CLIENT", reason: "Couldn't prepare a message for your Hermes instance.")
        }
        try await wsTask.send(.string(string))
    }

    /// Reads the next frame as `T`, turning a host `error` envelope into `HostError`.
    private func receiveReply<T: Codable>(_ type: T.Type, on wsTask: URLSessionWebSocketTask) async throws -> T {
        let message = try await wsTask.receive()
        guard case .string(let text) = message, let data = text.data(using: .utf8) else {
            throw HostError(code: "CLIENT", reason: "Your Hermes instance sent an unexpected reply.")
        }
        let decoder = JSONDecoder()
        if let header = try? decoder.decode(EnvelopeHeader.self, from: data), header.type == "error",
           let errorEnvelope = try? decoder.decode(Envelope<ErrorData>.self, from: data) {
            throw HostError(code: errorEnvelope.data.code, reason: errorEnvelope.data.reason)
        }
        return try decoder.decode(Envelope<T>.self, from: data).data
    }

    // MARK: - Chat
    public nonisolated static func makeChatSendEnvelope(text: String, instanceId: String, profileId: String,
                                                        files: [String]? = nil,
                                                        voice: VoiceDetails? = nil,
                                                        handsFree: Bool = false,
                                                        about: String? = nil,
                                                        review: [ReviewComment]? = nil,
                                                        heard: String? = nil,
                                                        projectId: String? = nil,
                                                        id: String = UUID().uuidString) -> Envelope<ChatSendData> {
        let chat = ChatKey(profileId)
        var data = ChatSendData(text: text, files: files, voice: voice, hands_free: handsFree ? true : nil,
                                about: about.map { ArtifactRef(artifact_id: $0) }, review: review,
                                heard: handsFree ? heard : nil)
        data.project_id = projectId
        return Envelope(id: id, type: "chat.send", instance_id: instanceId, profile_id: chat.profileId,
                        chat_id: chat.chatId, data: data)
    }

    /// Where something written for `key` goes: a plugin with one chat per agent has only the main one.
    private func reachable(_ key: String) -> String { hasMultipleChats ? key : ChatKey.agent(of: key) }

    /// Sends `text` to `chat` (the open one when not given). It shows in the chat straight away, is kept on the
    /// phone until the instance has it, and goes once connected (docs/message-delivery.md).
    public func sendMessage(_ text: String, files: [ChatFile] = [], voice: VoiceDetails? = nil,
                            handsFree: Bool = false, about: ArtifactCard? = nil,
                            review: [ReviewComment]? = nil, heard: String? = nil, to chat: String? = nil) async {
        let chat = reachable(chat ?? activeProfileId)
        // Nothing goes to a deleted group.
        if GroupData.isKey(chat), group(for: chat) == nil { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !files.isEmpty || review?.isEmpty == false,
              let instanceId = savedHost?.instanceId else {
            return
        }
        var message = OutgoingMessage(instanceId: instanceId, profileId: chat, text: trimmed)
        message.files = files.map(OutgoingFile.init(uploaded:))
        message.voice = voice
        message.handsFree = handsFree
        message.heard = handsFree ? heard : nil
        message.about = about
        message.review = review
        add(message)
        await sendWaiting(in: chat)
    }

    private func refuseDeletedGroup(_ chat: String) throws {
        guard GroupData.isKey(chat), group(for: chat) == nil else { return }
        throw HostError(code: "GROUP_DELETED", reason: "This group was deleted.")
    }

    /// Sends photos and files on the phone, with or without text, to `chat`. Throws, with nothing sent, when the
    /// phone can't keep its own copies; after that the originals aren't needed any more.
    public func sendFiles(_ files: [LKPendingAttachment], text: String, to chat: String) throws {
        guard let instanceId = savedHost?.instanceId, !files.isEmpty else { return }
        let chat = reachable(chat)
        try refuseDeletedGroup(chat)
        if let big = files.first(where: { $0.size > Self.maxFileBytes }) {
            throw HostError(code: "FILE_TOO_LARGE", reason: "\(big.name) is too big: files can be up to 100 MB.")
        }
        var message = OutgoingMessage(instanceId: instanceId, profileId: chat,
                                      text: text.trimmingCharacters(in: .whitespacesAndNewlines))
        do {
            for file in files {
                var kept = try delivery.keep(file.url, name: file.name, mime: file.mime, for: message)
                // On the instance already (a project's file): it goes by its id. The copy is only for Try Again.
                kept.uploaded = file.uploaded
                kept.copyOf = file.copyOf
                message.files.append(kept)
            }
        } catch {
            delivery.deleteFiles(of: message)
            throw error
        }
        add(message)
        Task { [weak self] in await self?.sendWaiting(in: chat) }
    }

    // MARK: - Files (docs/files.md)

    /// Owner's decision: up to 100 MB per file, 10 per message.
    public nonisolated static let maxFileBytes = 100 * 1024 * 1024
    public nonisolated static let maxTaskFileBytes = 25 * 1024 * 1024
    public nonisolated static let maxFilesPerMessage = 10

    /// Where downloaded and sent files are kept on the phone (iOS may clear it; they're
    /// fetched again from the instance).
    /// Kept, not a cache iOS may clear (owner, 2026-11-15: voice notes shouldn't need fetching again).
    public var fileCacheRoot: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Lekora/files", isDirectory: true)
    private var downloads: [String: Task<URL, Error>] = [:]
    /// The downloads only a row's picture waits for: they pause while a call is on (its voice needs the connection).
    private var forPictures: Set<String> = []

    /// Where this file is (or will be) kept on the phone.
    public func localFileURL(_ file: ChatFile) -> URL {
        let instance = (savedHost?.instanceId ?? "unpaired").replacingOccurrences(of: "/", with: "_")
        let name = file.name.replacingOccurrences(of: "/", with: "_")
        return fileCacheRoot.appendingPathComponent(instance, isDirectory: true)
            .appendingPathComponent(file.file_id, isDirectory: true)
            .appendingPathComponent(name.isEmpty ? "file" : name)
    }

    /// The file on the phone, if it's here already.
    public func cachedFileURL(_ file: ChatFile) -> URL? {
        if file.file_id.hasPrefix(OutgoingFile.localPrefix) {
            // Not on the instance yet: the copy waiting to be sent.
            for message in outbox {
                if let waiting = message.files.first(where: { $0.localId == file.file_id }) { return delivery.url(of: waiting, in: message) }
            }
            return nil
        }
        let url = localFileURL(file)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// The file on the phone, fetched from the instance in pieces if needed. During a call the connection is for the
    /// voice: the sound of the chat's voice notes is only fetched once it's over (`inCall`: the call itself needs it).
    /// `forPicture`: only for the row's picture (`FilePicture`).
    public func fileURL(for file: ChatFile, inCall: Bool = false, forPicture: Bool = false) async throws -> URL {
        if let cached = cachedFileURL(file) { return cached }
        while !inCall, callChat != nil, file.kind == "audio" { try await Task.sleep(nanoseconds: 300_000_000) }
        if let cached = cachedFileURL(file) { return cached }
        return try await sharing(file.file_id, forPicture: forPicture) { client in try await client.download(file) }
    }

    /// One download per file, however many wait for it (a row's picture and a tap). It's nobody's own: one of them
    /// giving up doesn't stop it for the others.
    private func sharing(_ key: String, forPicture: Bool,
                         _ fetch: @escaping @MainActor (GatewayClient) async throws -> URL) async throws -> URL {
        if !forPicture { forPictures.remove(key) }  // somebody wants the file itself now
        if let running = downloads[key] { return try await running.value }
        if forPicture { forPictures.insert(key) }
        let task = Task { @MainActor [weak self] () throws -> URL in
            guard let self else { throw CancellationError() }
            defer {
                self.downloads[key] = nil
                self.forPictures.remove(key)
            }
            return try await fetch(self)
        }
        downloads[key] = task
        return try await task.value
    }

    /// Files kept on the phone stay out of iCloud backups (they're on the Hermes instance anyway).
    private func keepOutOfBackups() {
        try? FileManager.default.createDirectory(at: fileCacheRoot, withIntermediateDirectories: true)
        var root = fileCacheRoot
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
    }

    private func download(_ file: ChatFile) async throws -> URL {
        keepOutOfBackups()
        let target = localFileURL(file)
        try await fetch(file.file_id, to: target) { offset in
            let piece = try await request(type: "file.read", data: FileReadData(file_id: file.file_id, offset: offset),
                                          reply: FileReadResult.self, timeout: 30)
            return (piece.data, piece.size, piece.done)
        }
        return target
    }

    /// Fetches a file to `target` piece by piece. Each piece has to go on from the one before, in a file that stays the
    /// same size: anything else ends in an error, never in a broken file kept as a whole one, or in asking for ever.
    private func fetch(_ key: String, to target: URL,
                       piece: (Int) async throws -> (data: String, size: Int, done: Bool)) async throws {
        let folder = target.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let partial = folder.appendingPathComponent(".download")
        FileManager.default.createFile(atPath: partial.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: partial) }
        let handle = try FileHandle(forWritingTo: partial)
        defer { try? handle.close() }
        var offset = 0
        var size: Int?
        while true {
            while callChat != nil, forPictures.contains(key) { try await Task.sleep(nanoseconds: 300_000_000) }
            let got: (data: String, size: Int, done: Bool)
            do {
                got = try await piece(offset)
            } catch is DecodingError {
                throw HostError(code: "INVALID_FILE", reason: "The file arrived damaged.")
            } catch let error where !(error is HostError || error is CancellationError) {
                // The connection's own words ("Socket is not connected") say nothing to the owner.
                throw HostError(code: "DISCONNECTED", reason: "The connection to the Hermes instance was lost.")
            }
            guard let bytes = Data(base64Encoded: got.data) else {
                throw HostError(code: "INVALID_FILE", reason: "The file arrived damaged.")
            }
            guard got.size == size ?? got.size, offset + bytes.count <= got.size else {
                throw HostError(code: "INVALID_FILE", reason: "The file changed while it was being fetched. Try again.")
            }
            size = got.size
            try handle.write(contentsOf: bytes)
            offset += bytes.count
            if offset == got.size { break }
            guard !got.done, !bytes.isEmpty else {
                throw HostError(code: "INVALID_FILE", reason: "Only part of the file arrived. Try again.")
            }
        }
        try handle.close()
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: partial, to: target)
    }

    /// Sends a file on the phone to the instance in pieces; it's then ready to go with a
    /// message. A copy is kept so it shows straight away in the chat.
    public func uploadFile(at source: URL, name: String, mime: String, to profileId: String, copyOf: String? = nil,
                           progress: @escaping (Double) -> Void = { _ in },
                           wanted: @escaping () -> Bool = { true }) async throws -> ChatFile {
        uploadsRunning += 1
        defer { uploadsRunning -= 1 }
        let size = (try FileManager.default.attributesOfItem(atPath: source.path)[.size] as? NSNumber)?.intValue ?? 0
        guard size <= Self.maxFileBytes else {
            throw HostError(code: "FILE_TOO_LARGE", reason: "Files can be up to 100 MB.")
        }
        let begun = try await request(type: "file.upload.begin", profileId: profileId,
                                      data: FileUploadBeginData(name: name, mime: mime, size: size, copy_of: copyOf),
                                      reply: FileUploadBeginResult.self, timeout: 20)
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        var offset = 0
        progress(0)
        while offset < size {
            guard wanted() else { throw CancellationError() }
            let bytes = try handle.read(upToCount: max(begun.chunk_size, 1)) ?? Data()
            guard !bytes.isEmpty else { break }
            let answer = try await request(type: "file.upload.chunk", profileId: profileId,
                                           data: FileUploadChunkData(file_id: begun.file_id, offset: offset,
                                                                     data: bytes.base64EncodedString()),
                                           reply: FileUploadChunkResult.self, timeout: 90)
            offset = answer.received
            progress(size == 0 ? 1 : Double(offset) / Double(size))
        }
        let done = try await request(type: "file.upload.end", profileId: profileId, data: FileIdData(file_id: begun.file_id),
                                     reply: FileUploadEndResult.self, timeout: 20)
        progress(1)
        let kept = localFileURL(done.file)
        try? FileManager.default.createDirectory(at: kept.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.copyItem(at: source, to: kept)
        return done.file
    }

    /// Sends a recording as a voice note to `chat` (the open one when not given): uploaded, then sent with its length
    /// and waveform; Hermes transcribes it (docs/voice.md). Throws, with nothing sent, when the phone can't keep its
    /// own copy; after that the recording isn't needed any more.
    public func sendVoiceNote(at recording: URL, duration: Double, waveform: [Double],
                              handsFree: Bool = false, heard: String? = nil, to chat: String? = nil) throws {
        guard let instanceId = savedHost?.instanceId else {
            throw HostError(code: "DISCONNECTED", reason: "Not connected to the Hermes instance.")
        }
        let chat = reachable(chat ?? activeProfileId)
        try refuseDeletedGroup(chat)
        var message = OutgoingMessage(instanceId: instanceId, profileId: chat, text: "")
        message.voice = VoiceDetails(duration: duration, waveform: waveform)
        message.handsFree = handsFree
        message.heard = handsFree ? heard : nil
        do {
            message.files = [try delivery.keep(recording, name: recording.lastPathComponent, mime: "audio/mp4", for: message)]
        } catch {
            delivery.deleteFiles(of: message)
            throw error
        }
        add(message)
        Task { [weak self] in await self?.sendWaiting(in: chat) }
    }

    // MARK: - Hearing replies (docs/voice.md §2)

    /// Each agent's voice settings, as last read from the instance.
    /// By chat (docs/multiple-chats.md): whether replies are spoken, and in which style, is each chat's own;
    /// the voice itself is the agent's, so `keep` gives it to all of that agent's chats.
    @Published public private(set) var voiceSettings: [String: AgentVoiceSettings] = [:]
    /// Each agent's Hermes voice, if it has a cloud one.
    @Published public private(set) var hermesVoice = ByAgent<HermesVoiceInfo>()

    /// The default personality-voice instructions, from the instance.
    @Published public private(set) var defaultStyleInstructions: String?

    public func loadVoiceSettings(for profileId: String) async {
        guard let got = try? await request(type: "voice.settings.get", profileId: profileId, data: EmptyData(),
                                           reply: VoiceSettingsGetResult.self, timeout: 20) else { return }
        keep(got.settings, for: profileId)
        hermesVoice[profileId] = got.hermes_voice
        if let text = got.default_style_instructions { defaultStyleInstructions = text }
    }

    // MARK: - Past chats (docs/chats.md)

    /// Each agent's current Hermes conversation (the chat shows only it; earlier ones fold away).
    @Published public private(set) var currentChat: [String: String] = [:]
    @Published public private(set) var pastChats = ByAgent<[ChatSessionInfo]>()

    /// False when the instance didn't answer.
    @discardableResult
    public func loadChats(for profileId: String) async -> Bool {
        let asked = titleTick()
        let agent = ChatKey.agent(of: profileId)
        guard let got = try? await request(type: "chats.list", profileId: agent, data: ChatsQuery(query: nil),
                                           reply: ChatSessionsData.self, timeout: 20) else { return false }
        freshTitles(got.chats, in: agent, asked: asked)
        pastChats[agent] = got.chats
        if let current = got.current { currentChat[agent] = current }  // the main chat is on it
        // The conversation of the chat that asks.
        if let own = profileId == agent ? got.current : currentChat[profileId] {
            await loadConversation(own, in: profileId)
        }
        return true
    }

    /// The current conversation's messages, each with its conversation: messages kept on the phone
    /// from before learn which one they're in (so nothing from another conversation shows).
    private func loadConversation(_ sessionId: String, in profileId: String) async {
        guard let messages = try? await chatHistory(sessionId, in: profileId) else { return }
        applyPage(messages, hasMore: true, for: profileId, moves: false)
        cacheChanged()
    }

    /// Past chats whose title or messages contain `query` (with the matching words).
    public func searchChats(_ query: String, in profileId: String) async throws -> [ChatSessionInfo] {
        let asked = titleTick()
        let found = try await request(type: "chats.list", profileId: profileId, data: ChatsQuery(query: query),
                                      reply: ChatSessionsData.self, timeout: 30).chats
        freshTitles(found, in: ChatKey.agent(of: profileId), asked: asked)
        return found
    }

    public func chatHistory(_ sessionId: String, in profileId: String) async throws -> [ChatMessageData] {
        try await request(type: "chat.history", profileId: profileId, data: ChatSessionRef(session_id: sessionId),
                          reply: ChatHistoryResult.self, timeout: 30).messages
    }

    /// Continue an earlier conversation (Hermes' own /resume).
    public func resumeChat(_ sessionId: String, in profileId: String) async throws {
        let profileId = ChatKey.agent(of: profileId)  // the main chat's
        _ = try await request(type: "chat.resume", profileId: profileId, data: ChatSessionRef(session_id: sessionId),
                              reply: ChatSessionRef.self, timeout: 30)
        currentChat[profileId] = sessionId
        // Its messages may not be on the phone yet: fetch them into the chat.
        await loadConversation(sessionId, in: profileId)
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        await loadChats(for: profileId)
        await loadSettings(for: profileId)  // the chat's title is the resumed one's
        await loadOverview()
    }

    // MARK: - Chats everywhere (docs/continuity.md, protocol.md §30)

    /// Each agent's latest chat from any app and the next few (Home). Kept in the cache, so
    /// Home draws them straight away, offline too.
    @Published public private(set) var chatsOverview: [String: AgentChatsOverview] = [:]
    /// Lekora may continue chats started in other apps (Hermes' admin list has Lekora on it).
    @Published public private(set) var continuityAllowed = false

    public func loadOverview() async {
        let asked = titleTick()
        guard let got = try? await request(type: "chats.overview", data: ChatsOverviewQuery(),
                                           reply: ChatsOverviewData.self, timeout: 20) else { return }
        for agent in got.agents {
            freshTitles([agent.latest].compactMap { $0 } + agent.recent, in: agent.profile_id, asked: asked)
        }
        var fresh: [String: AgentChatsOverview] = [:]
        for agent in got.agents where fresh[agent.profile_id] == nil {
            fresh[agent.profile_id] = AgentChatsOverview(profile_id: agent.profile_id,
                                                         latest: agent.latest.map { stamped($0, profileId: agent.profile_id) },
                                                         recent: agent.recent.map { stamped($0, profileId: agent.profile_id) })
        }
        if fresh != chatsOverview {
            chatsOverview = fresh
            cacheChanged()
        }
    }

    /// One agent's conversations from every app (All Chats): newest first, paged back with `before`;
    /// or by most messages / highest cost (`sort`), paged with `offset`.
    public func listChats(in profileId: String, query: String? = nil, includeAutomated: Bool = false,
                          before: Double? = nil, limit: Int = 50, sort: ChatSort = .recent,
                          offset: Int? = nil) async throws -> ChatSessionsData {
        let asked = titleTick()
        let got = try await request(type: "chats.list", profileId: profileId,
                                    data: ChatsQuery(query: query, include_automated: includeAutomated,
                                                     before: before, limit: limit,
                                                     sort: sort == .recent ? nil : sort.rawValue,
                                                     offset: sort == .recent ? nil : offset),
                                    reply: ChatSessionsData.self, timeout: 30)
        let agent = ChatKey.agent(of: profileId)
        freshTitles(got.chats, in: agent, asked: asked)
        return ChatSessionsData(current: got.current, chats: got.chats.map { stamped($0, profileId: agent) },
                                more: got.more)
    }

    /// Every agent's chats with these words (titles and messages), through Hermes' message search.
    public func searchEveryAgent(_ query: String, includeAutomated: Bool = false) async throws -> [ChatSessionInfo] {
        let asked = titleTick()
        let found = try await request(type: "chats.search", data: ChatsSearchQuery(query: query, include_automated: includeAutomated),
                                      reply: ChatsSearchData.self, timeout: 30).results.map { stamped($0, profileId: nil) }
        freshTitles(found, in: nil, asked: asked)
        return found
    }

    /// Lets Lekora continue chats from other apps (Hermes' admin list in Default's settings,
    /// backed up first). Returns what was written, in plain words.
    @discardableResult
    public func allowContinuity() async throws -> String {
        let got = try await request(type: "continuity.allow", data: EmptyData(),
                                    reply: ContinuityAllowResult.self, timeout: 30)
        continuityAllowed = got.allowed
        cacheChanged()
        return got.changed ?? ""
    }

    /// Continue Here (docs/continuity.md): Hermes' /resume. The tap is the go-ahead (owner, 2026-12-24: no
    /// question), so the first chat from another app also allows continuity. Returns what was written to
    /// allow it, if anything. Hermes' own refusal comes back as `RESUME_REFUSED` with its words.
    @discardableResult
    public func continueChat(_ sessionId: String, in profileId: String) async throws -> String? {
        do {
            try await resumeChat(sessionId, in: profileId)
            return nil
        } catch let error as HostError where error.code == "NEEDS_PERMISSION" {
            let changed = try await allowContinuity()
            try await resumeChat(sessionId, in: profileId)
            return changed
        }
    }

    /// Chats deleted while this connection is up ("<agent>/<chat id>"), here or on another phone:
    /// lists drop them straight away (All Chats, search results).
    @Published public private(set) var deletedChats: Set<String> = []

    public static func deletedKey(profileId: String, sessionId: String) -> String {
        ChatKey.agent(of: profileId) + "/" + sessionId
    }

    public func isDeleted(_ chat: ChatSessionInfo) -> Bool {
        guard let profileId = chat.profile_id else { return false }
        return deletedChats.contains(Self.deletedKey(profileId: profileId, sessionId: chat.session_id))
    }

    /// Deletes a chat from Hermes everywhere (Hermes' own delete; the instance keeps a copy first).
    /// The chat Lekora is on gets a fresh one first. Errors: `CHAT_ACTIVE` (the agent is still replying).
    public func deleteChat(_ sessionId: String, in profileId: String) async throws {
        let profileId = ChatKey.agent(of: profileId)
        deletingSessions.insert(sessionId)  // (not cleared: its chat may close after the answer)
        _ = try await request(type: "chat.delete", profileId: profileId, data: ChatSessionRef(session_id: sessionId),
                              reply: ChatSessionRef.self, timeout: 40)
        let wasCurrent = currentChat[profileId] == sessionId
        chatDeleted(sessionId, in: profileId)
        if wasCurrent { await loadChats(for: profileId) }  // the fresh conversation it's on now
        await loadOverview()
    }

    /// Gone from Hermes (here or on another phone): out of every list and the chat.
    private func chatDeleted(_ sessionId: String, in profileId: String) {
        deletedChats.insert(Self.deletedKey(profileId: profileId, sessionId: sessionId))
        if let overview = chatsOverview[profileId] {
            let left = ([overview.latest].compactMap { $0 } + overview.recent).filter { $0.session_id != sessionId }
            chatsOverview[profileId] = AgentChatsOverview(profile_id: profileId, latest: left.first,
                                                          recent: Array(left.dropFirst()))
        }
        pastChats[profileId]?.removeAll { $0.session_id == sessionId }
        timeline.removeEntries(for: profileId, session: sessionId)
        for (key, current) in currentChat where current == sessionId && ChatKey.agent(of: key) == profileId {
            currentChat[key] = nil
        }
        cacheChanged()
    }

    // MARK: Renaming a chat (owner, 2026-12-24; docs/continuity.md)

    /// New names given to chats while this app runs, here or on another phone, keyed like
    /// `deletedKey(profileId:sessionId:)` ("<agent>/<chat id>"). Lists a view keeps itself (All Chats,
    /// search results) show them through `displayTitle(for:)` / `retitled(_:)`; the lists kept here
    /// (Home's overview, the Lekora chat's past chats, Chat Settings) are updated in place.
    @Published public private(set) var renamedTitles: [String: String] = [:]
    /// What's newer: a name in `renamedTitles` or one in a list. Counts requests for chats and renames.
    private var titleClock = 0
    /// When each name in `renamedTitles` was learned, by `titleClock`.
    private var titlesAsOf: [String: Int] = [:]

    private func titleTick() -> Int {
        titleClock += 1
        return titleClock
    }

    /// A list came with Hermes' own names. For a chat renamed here before the list was asked for, the
    /// list's name is the newer one (it may have been renamed on the desktop since), so it takes the
    /// place of the one from here; lists that views keep from before show it too.
    private func freshTitles(_ chats: [ChatSessionInfo], in profileId: String?, asked: Int) {
        guard !renamedTitles.isEmpty else { return }
        for chat in chats {
            guard let agent = chat.profile_id ?? profileId else { continue }
            let key = Self.deletedKey(profileId: agent, sessionId: chat.session_id)
            guard let known = renamedTitles[key], asked > titlesAsOf[key] ?? 0 else { continue }
            titlesAsOf[key] = asked
            if known != chat.title { renamedTitles[key] = chat.title }
        }
    }

    /// The new name of a chat renamed while this app runs, or nil.
    public func renamedTitle(profileId: String, sessionId: String) -> String? {
        renamedTitles[Self.deletedKey(profileId: profileId, sessionId: sessionId)]
    }

    /// The name to show for a chat: its new name if it was renamed since the list came, else
    /// `fallback` (usually `chat.name`: its title, else its last words, else "Untitled chat").
    public func displayTitle(sessionId: String, profileId: String, fallback: String) -> String {
        renamedTitle(profileId: profileId, sessionId: sessionId) ?? fallback
    }

    /// The name to show for a chat summary (see `displayTitle(sessionId:profileId:fallback:)`).
    public func displayTitle(for chat: ChatSessionInfo) -> String {
        guard let profileId = chat.profile_id else { return chat.name }
        return displayTitle(sessionId: chat.session_id, profileId: profileId, fallback: chat.name)
    }

    /// The summary with its new name, if it was renamed since the list came (for views that build
    /// rows from a whole `ChatSessionInfo`, e.g. `LKChatLine.Content`).
    public func retitled(_ chat: ChatSessionInfo) -> ChatSessionInfo {
        guard let profileId = chat.profile_id,
              let title = renamedTitle(profileId: profileId, sessionId: chat.session_id), title != chat.title else { return chat }
        var chat = chat
        chat.title = title
        return chat
    }

    /// Renames a chat everywhere (Hermes' own title setter, so the desktop app shows it too) and
    /// returns the name as Hermes stored it (cleaned: spaces collapsed, invisible characters dropped).
    /// Every list on this phone and the other phones shows it straight away. Errors (`HostError`, its
    /// `reason` is a plain sentence to show): `INVALID_TITLE` (empty, too long, already used by
    /// another chat), `UNKNOWN_CHAT`, `CHAT_BUSY`, `UNAVAILABLE`.
    @discardableResult
    public func renameChat(_ sessionId: String, to title: String, in profileId: String) async throws -> String {
        let got = try await request(type: "chat.rename", profileId: profileId,
                                    data: ChatRename(session_id: sessionId, title: title),
                                    reply: ChatRename.self, timeout: 20)
        chatRenamed(got.session_id, to: got.title, in: profileId)
        return got.title
    }

    /// Renamed (here or on another phone): every list and the chat show the new name.
    private func chatRenamed(_ sessionId: String, to title: String, in profileId: String) {
        let key = Self.deletedKey(profileId: profileId, sessionId: sessionId)
        if renamedTitles[key] != title {  // a rename from this phone also comes back as news: not newer
            renamedTitles[key] = title
            titlesAsOf[key] = titleTick()
        }
        func retitle(_ chat: ChatSessionInfo) -> ChatSessionInfo {
            guard chat.session_id == sessionId, chat.title != title else { return chat }
            var chat = chat
            chat.title = title
            return chat
        }
        if let overview = chatsOverview[profileId] {
            let fresh = AgentChatsOverview(profile_id: profileId, latest: overview.latest.map(retitle),
                                           recent: overview.recent.map(retitle))
            if fresh != overview { chatsOverview[profileId] = fresh }
        }
        if let past = pastChats[profileId] {
            let fresh = past.map(retitle)
            if fresh != past { pastChats[profileId] = fresh }
        }
        // A live chat's own name (Chat Settings, the chat lists) when it's on that conversation.
        for (key, current) in currentChat where current == sessionId && ChatKey.agent(of: key) == profileId {
            if var settings = chatSettings[key], settings.title != title {
                settings.title = title
                chatSettings[key] = settings
            }
        }
        for (key, chat) in liveChats where chat.profile_id == profileId && chat.session_id == sessionId && chat.title != title {
            liveChats[key]?.title = title
        }
        cacheChanged()
    }

    /// A summary always says which instance and agent it's from (older plugins leave them out).
    private func stamped(_ chat: ChatSessionInfo, profileId: String?) -> ChatSessionInfo {
        var chat = chat
        if chat.instance_id == nil { chat.instance_id = savedHost?.instanceId }
        if chat.profile_id == nil { chat.profile_id = profileId }
        return chat
    }

    // MARK: - Projects (docs/projects.md, protocol.md §33)

    /// The instance's projects, the one changed last first. Nil: not known yet, or its plugin is from before
    /// projects, and then nothing about them shows. Kept in the cache, so Home draws them straight away.
    @Published public private(set) var projects: [ProjectSummary]?
    /// Counts `projects.changed` (an open project reads itself again).
    @Published public private(set) var projectChanges = 0
    /// This connection's plugin doesn't know these messages: not asked again until the next one.
    private var projectsUnknown = false
    /// Goes up with every list asked for, so an older answer never replaces a newer one.
    private var projectsRound = 0

    public func loadProjects() async {
        guard !projectsUnknown, case .connected = state else { return }
        projectsRound += 1
        let mine = projectsRound
        do {
            let got = try await request(type: "projects.list", data: EmptyData(), reply: ProjectsListResult.self, timeout: 20)
            guard mine == projectsRound else { return }
            setProjects(got.projects)
        } catch let error as HostError where error.code == "INVALID_MESSAGE" {
            projectsUnknown = true
            setProjects(nil)
        } catch {
            // Kept as it was; asked again with the next change or connection.
        }
    }

    private func setProjects(_ fresh: [ProjectSummary]?) {
        guard fresh != projects else { return }
        projects = fresh
        cacheChanged()
    }

    /// A project as the instance just said it is.
    private func putProject(_ project: ProjectSummary) {
        var all = projects ?? []
        if let index = all.firstIndex(where: { $0.id == project.id }) { all[index] = project } else { all.insert(project, at: 0) }
        projectsRound += 1  // a list asked for before this change isn't newer
        setProjects(all)
    }

    /// The project a chat is in.
    public func project(for profileId: String, session sessionId: String?) -> ProjectSummary? {
        // A new chat that isn't made yet: the project it will start in.
        if let pending = newChats[profileId], !pending.isEmpty { return projects?.first { $0.id == pending } }
        guard let sessionId else { return nil }
        return projects?.first { $0.contains(profileId: ChatKey.agent(of: profileId), sessionId: sessionId) }
    }

    public func projectDetail(_ projectId: String) async throws -> ProjectDetail {
        let asked = titleTick()
        var detail = try await request(type: "projects.get", data: ProjectRef(project_id: projectId),
                                       reply: ProjectDetail.self, timeout: 30)
        detail.chats = detail.chats.map { stamped($0, profileId: nil) }
        freshTitles(detail.chats, in: nil, asked: asked)
        putProject(detail.project)
        return detail
    }

    /// A new project, with `chat` in it when it's made from one.
    @discardableResult
    public func createProject(name: String, icon: String?, goal: String?, chat: ProjectChatRef? = nil) async throws -> ProjectSummary {
        let chat = chat.map { ProjectChatRef(profile_id: ChatKey.agent(of: $0.profile_id), session_id: $0.session_id) }
        let made = try await request(type: "projects.create",
                                     data: ProjectCreateData(name: name, icon: icon, goal: goal, chat: chat),
                                     reply: ProjectResult.self, timeout: 20).project
        if let chat { dropFromProjects(chat) }  // a chat is in one project only
        putProject(made)
        return made
    }

    @discardableResult
    public func updateProject(_ projectId: String, name: String, icon: String, goal: String) async throws -> ProjectSummary {
        let changed = try await request(type: "projects.update",
                                        data: ProjectUpdateData(project_id: projectId, name: name, icon: icon, goal: goal),
                                        reply: ProjectResult.self, timeout: 20).project
        putProject(changed)
        return changed
    }

    /// Removes the grouping only: its chats, tasks and files stay.
    public func deleteProject(_ projectId: String) async throws {
        _ = try await request(type: "projects.delete", data: ProjectRef(project_id: projectId), reply: ProjectRef.self, timeout: 20)
        projectsRound += 1
        setProjects(projects?.filter { $0.id != projectId })
    }

    /// Puts a chat in a project (moving it from another), or takes it out (`projectId` nil).
    /// `sessionId` "current": the one the chat `profileId` is on now.
    public func assignChat(_ sessionId: String, in profileId: String, to projectId: String?) async throws {
        var sessionId = sessionId
        let chatKey = profileId
        let profileId = ChatKey.agent(of: profileId)
        if sessionId == "current", ChatKey(chatKey).isExtra {
            if newChats[chatKey] != nil {
                // Not made yet: it starts there with its first message.
                noteNewChat(chatKey, projectId: projectId)
                for index in outbox.indices where outbox[index].profileId == chatKey { outbox[index].projectId = projectId }
                saveOutbox()
                cacheChanged()
                return
            }
            guard let own = currentChat[chatKey] ?? liveChats[chatKey]?.session_id else {
                throw HostError(code: "UNKNOWN_CHAT", reason: "Send a message in this chat first.")
            }
            sessionId = own
        }
        let got = try await request(type: "projects.assign",
                                    data: ProjectAssignData(profile_id: profileId, session_id: sessionId, project_id: projectId),
                                    reply: ProjectAssignData.self, timeout: 20)
        let actual = got.session_id == "current" ? currentChat[profileId] : got.session_id
        guard let actual else { return }
        let chat = ProjectChatRef(profile_id: profileId, session_id: actual)
        dropFromProjects(chat)
        if let projectId, var project = projects?.first(where: { $0.id == projectId }) {
            project.chats.append(chat)
            putProject(project)
        }
    }

    private func dropFromProjects(_ chat: ProjectChatRef) {
        guard let all = projects else { return }
        projectsRound += 1
        setProjects(all.map { project in
            var project = project
            project.chats.removeAll { $0 == chat }
            return project
        })
    }

    /// Adds a Board task to a project, or takes it out (not a hand-off).
    public func setProjectTask(_ projectId: String, board: String, taskId: String, on: Bool) async throws {
        putProject(try await request(type: "projects.task",
                                     data: ProjectTaskData(project_id: projectId, board: board, task_id: taskId, on: on),
                                     reply: ProjectResult.self, timeout: 20).project)
    }

    /// New Chat in This Project: Hermes' own New Chat, then that chat into the project. Throws
    /// `NewChatWouldStopWork` as `startNewChat` does, and puts nothing in unless the chat really moved on.
    public func startNewChat(in profileId: String, project projectId: String, stoppingWork: Bool = false) async throws {
        // Without knowing the chat it's on now, the old one could be taken for the new one.
        if currentChat[profileId] == nil, !(await loadChats(for: profileId)) {
            throw HostError(code: "NEW_CHAT", reason: "Couldn't check which chat \(agentName(profileId)) is on. Try again.")
        }
        let before = currentChat[profileId]
        let moved = try await startNewChat(in: profileId, stoppingWork: stoppingWork)
        // An agent that had no chat has no old one to pick up by mistake.
        guard moved || before == nil else {
            throw HostError(code: "NEW_CHAT", reason: "The new chat didn't start, so nothing was added to the project. Try again.")
        }
        try await assignChat("current", in: profileId, to: projectId)
    }

    // MARK: Adding your own files (docs/projects.md)

    /// Uploads that arrived but weren't confirmed as added to their project.
    private var unaddedUploads: [String: ChatFile] = [:]

    /// Stopped for good (`shutDown`): nothing more goes through it.
    var isRetired: Bool { isShutDown }

    /// Uploads a file on the phone and adds it to the project. `replacing`: an added file of the project that this
    /// one takes the place of (an edited text file). The upload is kept by `default`, which can't be deleted.
    /// Trying again with the same `url` after a lost answer asks about the same upload, so it isn't added twice;
    /// a file whose words changed needs a new `url`. `wanted` false: it stops, and isn't added. `uploaded` says
    /// the file's id once it's on the computer, before it's asked to join the project.
    @discardableResult
    public func addProjectFile(at url: URL, name: String, mime: String, to projectId: String, replacing: String? = nil,
                               progress: @escaping (Double) -> Void = { _ in },
                               wanted: @escaping () -> Bool = { true },
                               uploaded: (String) -> Void = { _ in }) async throws -> ProjectFile {
        let key = [savedHost?.instanceId ?? "", projectId, url.path].joined(separator: "\n")
        let socket = webSocketTask
        do {
            let sent: ChatFile
            if let earlier = unaddedUploads[key] {
                sent = earlier
                progress(1)
            } else {
                sent = try await uploadFile(at: url, name: name, mime: mime, to: "default", progress: progress,
                                            wanted: { !Task.isCancelled && wanted() })
                unaddedUploads[key] = sent
            }
            uploaded(sent.file_id)
            guard wanted() else {
                unaddedUploads[key] = nil
                throw CancellationError()
            }
            do {
                let added = try await request(type: "projects.files.add",
                                              data: ProjectFileAddData(project_id: projectId, file_id: sent.file_id,
                                                                       replaces: replacing),
                                              reply: ProjectFileAddResult.self, timeout: 20).file
                unaddedUploads[key] = nil
                return added
            } catch let error as HostError where error.code != "DISCONNECTED" && error.code != "TIMEOUT" {
                unaddedUploads[key] = nil  // refused: next time it goes up afresh
                throw error
            }
        } catch let error as HostError {
            // The connection may be dead without iOS knowing.
            if error.code == "TIMEOUT" { checkConnection(patience: uploadPingTimeout) }
            throw error
        } catch {
            guard [NSURLErrorDomain, NSPOSIXErrorDomain].contains((error as NSError).domain) else { throw error }
            if let socket { dropConnection(socket) }  // the connection's fault, not the file's
            throw HostError(code: "DISCONNECTED", reason: "The connection to the Hermes instance was lost.")
        }
    }

    /// Takes an added file off the project; the file itself stays on the Hermes machine.
    public func removeProjectFile(_ fileId: String, from projectId: String) async throws {
        _ = try await request(type: "projects.files.remove", data: ProjectFileRef(project_id: projectId, file_id: fileId),
                              reply: ProjectFileRef.self, timeout: 20)
    }

    /// A project's file as an attachment for a chat's message bar, with its own copy in the temporary folder.
    public func projectAttachment(for file: ProjectFile) async throws -> LKPendingAttachment {
        let chatFile = file.file
        let source = try await fileURL(for: chatFile)
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Attachments/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let last = file.name.replacingOccurrences(of: "/", with: "_")
        let target = folder.appendingPathComponent(["", ".", ".."].contains(last) ? "file" : last)
        try FileManager.default.copyItem(at: source, to: target)
        var item = LKPendingAttachment(url: target, name: file.name, mime: file.mime, size: file.size)
        // Any agent's message can name a file a project lists (added, or sent in its chats): it goes by its id.
        item.uploaded = chatFile
        return item
    }

    // MARK: - Artifacts (docs/artifacts.md)

    /// The newest version of each artifact the instance told this phone about (open viewers reload).
    @Published public private(set) var artifactVersions: [String: Int] = [:]

    public func artifacts(for profileId: String) async throws -> [ArtifactCard] {
        try await request(type: "artifacts.list", profileId: profileId, data: EmptyData(),
                          reply: ArtifactsListResult.self, timeout: 20).artifacts
    }

    public func artifact(_ id: String, version: Int? = nil, in profileId: String) async throws -> ArtifactDetail {
        try await request(type: "artifact.get", profileId: profileId, data: ArtifactGetData(artifact_id: id, version: version),
                          reply: ArtifactDetail.self, timeout: 30)
    }

    /// Your edit, as a new version. Throws `ARTIFACT_CHANGED` when a newer version exists.
    public func saveArtifact(_ id: String, content: String, baseVersion: Int, note: String? = nil,
                             in profileId: String) async throws -> ArtifactCard {
        let saved = try await request(type: "artifact.save", profileId: profileId,
                                      data: ArtifactSaveData(artifact_id: id, content: content, base_version: baseVersion, note: note),
                                      reply: ArtifactSaveResult.self, timeout: 30).artifact
        artifactVersions[id] = saved.version
        return saved
    }

    /// What an artifact's page remembers (its localStorage), kept on the Hermes instance for the next opening.
    public func saveArtifactPageState(_ id: String, state: [String: String], in profileId: String) async throws {
        _ = try await request(type: "artifact.state.save", profileId: profileId,
                              data: ArtifactPageStateData(artifact_id: id, state: state),
                              reply: ArtifactPageStateResult.self, timeout: 30)
    }

    // MARK: - Schedules (docs/scheduler.md)

    /// Counts "an agent's schedules changed" notices (open schedule screens reload).
    @Published public private(set) var schedulesChanges = 0
    public private(set) var lastSchedulesChange: String?

    /// Every agent's schedules, or one agent's.
    public func schedules(for profileId: String? = nil) async throws -> [ScheduleJob] {
        try await request(type: "schedules.list", profileId: profileId, data: EmptyData(),
                          reply: SchedulesListResult.self, timeout: 30).jobs
    }

    /// What Hermes understands from a schedule ("weekdays at 9am"): its words and the next times.
    public func previewSchedule(_ text: String) async throws -> SchedulePreview {
        try await request(type: "schedule.preview", data: SchedulePreviewData(schedule: text),
                          reply: SchedulePreview.self, timeout: 15)
    }

    /// A draft from the user's words ("every weekday morning, summarise my inbox"), checked with Hermes.
    public func draftSchedule(_ description: String, for profileId: String) async throws -> ScheduleDraft {
        try await request(type: "schedule.draft", profileId: profileId, data: ScheduleDraftData(description: description),
                          reply: ScheduleDraft.self, timeout: 90)
    }

    @discardableResult
    public func createSchedule(_ data: ScheduleCreateData, for profileId: String) async throws -> ScheduleJob {
        try await request(type: "schedule.create", profileId: profileId, data: data, reply: ScheduleJobResult.self, timeout: 30).job
    }

    @discardableResult
    public func updateSchedule(_ jobId: String, _ changes: ScheduleChanges, for profileId: String) async throws -> ScheduleJob {
        try await request(type: "schedule.update", profileId: profileId, data: ScheduleUpdateData(job_id: jobId, changes: changes, provider: changes.provider),
                          reply: ScheduleJobResult.self, timeout: 30).job
    }

    /// `schedule.pause`, `schedule.resume` or `schedule.run` (due at the next tick).
    @discardableResult
    public func scheduleAction(_ action: String, _ jobId: String, for profileId: String) async throws -> ScheduleJob {
        try await request(type: "schedule." + action, profileId: profileId, data: ScheduleJobRef(job_id: jobId),
                          reply: ScheduleJobResult.self, timeout: 30).job
    }

    public func deleteSchedule(_ jobId: String, for profileId: String) async throws {
        _ = try await request(type: "schedule.delete", profileId: profileId, data: ScheduleJobRef(job_id: jobId),
                              reply: ScheduleDeleteResult.self, timeout: 30)
    }

    public func scheduleRuns(_ jobId: String, for profileId: String) async throws -> [ScheduleRun] {
        try await request(type: "schedule.runs", profileId: profileId, data: ScheduleJobRef(job_id: jobId),
                          reply: ScheduleRunsResult.self, timeout: 30).runs
    }

    public func scheduleOutput(_ jobId: String, run runId: String, for profileId: String) async throws -> String {
        try await request(type: "schedule.output", profileId: profileId, data: ScheduleOutputData(job_id: jobId, run_id: runId),
                          reply: ScheduleOutputResult.self, timeout: 30).text
    }

    // MARK: - Board (docs/kanban.md)

    /// Counts the instance's "something changed on a board" notices (an open board or task reloads).
    @Published public private(set) var kanbanChanges = 0
    public private(set) var lastKanbanChange: KanbanChangedData?

    public func kanbanBoard(_ board: String? = nil, archived: Bool = false) async throws -> KanbanBoardResult {
        try await request(type: "kanban.board", data: KanbanBoardRequest(board: board, archived: archived),
                          reply: KanbanBoardResult.self, timeout: 30)
    }

    public func kanbanTask(_ taskId: String, board: String?) async throws -> KanbanTaskResult {
        try await request(type: "kanban.task", data: KanbanTaskRequest(board: board, task_id: taskId),
                          reply: KanbanTaskResult.self, timeout: 30)
    }

    @discardableResult
    public func createTask(on board: String?, title: String, body: String?, assignee: String?, priority: Int,
                           waitsOn: [String] = [], triage: Bool = false, due: Date? = nil, model: String? = nil,
                           provider: String? = nil, effort: String? = nil, goal: Bool = false, maxMinutes: Int? = nil,
                           skills: [String] = [], requestId: String? = nil) async throws -> KanbanCard {
        try await kanbanChange("kanban.create", KanbanCreateData(
            board: board, title: title, body: body, assignee: assignee, priority: priority, parents: waitsOn, triage: triage,
            due_at: due?.timeIntervalSince1970.rounded(), model: model, provider: provider, effort: effort,
            goal: goal ? true : nil, max_minutes: maxMinutes, skills: skills.isEmpty ? nil : skills, request_id: requestId))
    }

    /// Changes only what's set in `edit`.
    @discardableResult
    public func editTask(_ taskId: String, on board: String?, _ edit: KanbanEdit) async throws -> KanbanCard {
        try await kanbanChange("kanban.edit", KanbanEditData(board: board, task_id: taskId, edit: edit))
    }

    /// Every task with these words, finished ones too; or, without words, one status's tasks (older pages).
    /// `assignee`: nil everyone's, `.some(nil)` nobody's.
    public func searchTasks(_ query: String, on board: String?, status: String? = nil, assignee: String?? = nil,
                            offset: Int = 0, limit: Int = 60) async throws -> KanbanSearchResult {
        try await request(type: "kanban.search", data: KanbanSearchData(board: board, query: query, status: status, assignee: assignee,
                                                                        offset: offset, limit: limit),
                          reply: KanbanSearchResult.self, timeout: 30)
    }

    /// The answer a blocked (or reviewed) task waits for; then it goes on.
    @discardableResult
    public func answerTask(_ taskId: String, on board: String?, _ text: String, requestId: String? = nil) async throws -> KanbanCard {
        try await kanbanChange("kanban.answer", KanbanAnswerData(board: board, task_id: taskId, text: text, request_id: requestId))
    }

    /// Sends a file on the phone up and puts it on the task.
    @discardableResult
    public func attachToTask(_ taskId: String, on board: String?, _ file: LKPendingAttachment) async throws -> KanbanCard {
        // Hermes' own limit for a task's file: said before sending, not after.
        let size = (try FileManager.default.attributesOfItem(atPath: file.url.path)[.size] as? NSNumber)?.intValue ?? 0
        guard size <= Self.maxTaskFileBytes else {
            throw HostError(code: "FILE_TOO_LARGE", reason: "Hermes keeps files up to 25 MB with a task.")
        }
        let sent = try await uploadFile(at: file.url, name: file.name, mime: file.mime, to: profiles.first?.profile_id ?? activeProfileId)
        return try await kanbanChange("kanban.attach", KanbanAttachData(board: board, task_id: taskId, file_id: sent.file_id,
                                                                        request_id: file.id.uuidString))
    }

    @discardableResult
    public func removeTaskFile(_ file: KanbanFile, from taskId: String, on board: String?) async throws -> KanbanCard {
        try await kanbanChange("kanban.detach", KanbanFileData(board: board, task_id: taskId, attachment_id: file.id))
    }

    /// Where a task's file is (or will be) on the phone, until iOS clears its temporary files.
    private func localTaskFile(_ file: KanbanFile, of taskId: String, on board: String?) -> URL {
        let folder = "\(savedHost?.instanceId ?? "host")-\(board ?? "board")-\(taskId)-\(file.id)".replacingOccurrences(of: "/", with: "_")
        let name = (file.name as NSString).lastPathComponent
        return FileManager.default.temporaryDirectory.appendingPathComponent("TaskFiles", isDirectory: true)
            .appendingPathComponent(folder, isDirectory: true)
            .appendingPathComponent(["", ".", "..", "/", ".download"].contains(name) ? "file" : name)
    }

    /// A task's file, if it's on the phone already.
    public func cachedTaskFile(_ file: KanbanFile, of taskId: String, on board: String?) -> URL? {
        let url = localTaskFile(file, of: taskId, on: board)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Brings a task's file to the phone (kept until iOS clears its temporary files). `forPicture`: only for the row's
    /// picture (`FilePicture`).
    public func taskFile(_ file: KanbanFile, of taskId: String, on board: String?, forPicture: Bool = false) async throws -> URL {
        if let cached = cachedTaskFile(file, of: taskId, on: board) { return cached }
        let target = localTaskFile(file, of: taskId, on: board)
        return try await sharing(target.path, forPicture: forPicture) { client in
            try await client.fetch(target.path, to: target) { offset in
                let piece = try await client.request(type: "kanban.file",
                                                     data: KanbanFileData(board: board, task_id: taskId, attachment_id: file.id, offset: offset),
                                                     reply: KanbanFilePiece.self, timeout: 30)
                return (piece.data, piece.size, piece.done)
            }
            return target
        }
    }

    /// The end of what the worker printed.
    public func taskLog(_ taskId: String, on board: String?) async throws -> KanbanLogResult {
        try await request(type: "kanban.log", data: KanbanTaskRequest(board: board, task_id: taskId),
                          reply: KanbanLogResult.self, timeout: 30)
    }

    /// The models a task can be given.
    public func taskModels() async throws -> [KanbanModelProvider] {
        try await request(type: "kanban.models", data: EmptyData(), reply: KanbanModelsResult.self, timeout: 45).providers
    }

    /// Hermes' AI helpers: "specify" (write it up), "decompose" (split it), "estimate". Each uses a little AI.
    public func assistTask(_ taskId: String, on board: String?, _ action: String) async throws -> KanbanAssistResult {
        try await request(type: "kanban.assist", data: KanbanAssistData(board: board, task_id: taskId, action: action),
                          reply: KanbanAssistResult.self, timeout: 180)
    }

    /// For good; the plugin keeps a copy on the Hermes instance first.
    public func deleteTask(_ taskId: String, on board: String?) async throws {
        _ = try await request(type: "kanban.delete", data: KanbanTaskRequest(board: board, task_id: taskId),
                              reply: KanbanDeleted.self, timeout: 30)
    }

    public func moveTasks(_ ids: [String], on board: String?, to status: String) async throws -> KanbanBulkResult {
        try await bulk(ids, board, "kanban.move", KanbanBulkFields(status: status))
    }

    /// `stopFirst`: running ones are stopped, and the new agent picks them up.
    public func assignTasks(_ ids: [String], on board: String?, to assignee: String?, stopFirst: Bool = false) async throws -> KanbanBulkResult {
        try await bulk(ids, board, "kanban.assign", KanbanBulkFields(assignee: .some(assignee), stop: stopFirst ? true : nil))
    }

    public func deleteTasks(_ ids: [String], on board: String?) async throws -> KanbanBulkResult {
        try await bulk(ids, board, "kanban.delete", KanbanBulkFields())
    }

    private func bulk(_ ids: [String], _ board: String?, _ change: String, _ fields: KanbanBulkFields) async throws -> KanbanBulkResult {
        try await request(type: "kanban.bulk", data: KanbanBulkData(board: board, task_ids: ids, change: change, fields: fields),
                          reply: KanbanBulkResult.self, timeout: 120)
    }

    /// A new board; answers its id with every board.
    public func createBoard(name: String, description: String, icon: String, color: String?) async throws -> KanbanBoardsResult {
        try await request(type: "kanban.board.create",
                          data: KanbanBoardEditData(name: name, description: description, icon: icon, color: color),
                          reply: KanbanBoardsResult.self, timeout: 30)
    }

    public func editBoard(_ slug: String, name: String, description: String, icon: String, color: String?) async throws -> KanbanBoardsResult {
        try await request(type: "kanban.board.edit",
                          data: KanbanBoardEditData(board: slug, name: name, description: description, icon: icon, color: color ?? ""),
                          reply: KanbanBoardsResult.self, timeout: 30)
    }

    /// Put away with its tasks (Hermes keeps it in its archive).
    public func archiveBoard(_ slug: String) async throws -> KanbanBoardsResult {
        try await request(type: "kanban.board.archive", data: KanbanBoardEditData(board: slug),
                          reply: KanbanBoardsResult.self, timeout: 30)
    }

    /// The board agents add to when nobody says which.
    public func useBoard(_ slug: String) async throws -> KanbanBoardsResult {
        try await request(type: "kanban.board.use", data: KanbanBoardEditData(board: slug),
                          reply: KanbanBoardsResult.self, timeout: 30)
    }

    /// To another status (Hermes' rules decide; a refusal says why). `note`: why it's blocked, or what was done.
    @discardableResult
    public func moveTask(_ taskId: String, on board: String?, to status: String, note: String? = nil) async throws -> KanbanCard {
        try await kanbanChange("kanban.move", KanbanMoveData(board: board, task_id: taskId, status: status, note: note))
    }

    @discardableResult
    public func assignTask(_ taskId: String, on board: String?, to assignee: String?, stopFirst: Bool = false) async throws -> KanbanCard {
        try await kanbanChange("kanban.assign", KanbanAssignData(board: board, task_id: taskId, assignee: assignee,
                                                                stop: stopFirst ? true : nil))
    }

    @discardableResult
    public func commentOnTask(_ taskId: String, on board: String?, _ body: String, requestId: String? = nil) async throws -> KanbanCard {
        try await kanbanChange("kanban.comment", KanbanCommentData(board: board, task_id: taskId, body: body, request_id: requestId))
    }

    /// The task waits on `parentId` (or, with `remove`, no longer does).
    @discardableResult
    public func linkTask(_ taskId: String, on board: String?, waitsOn parentId: String, remove: Bool = false) async throws -> KanbanCard {
        try await kanbanChange("kanban.link", KanbanLinkData(board: board, task_id: taskId, parent_id: parentId, remove: remove))
    }

    /// Stops a running task; it waits as blocked.
    @discardableResult
    public func stopTask(_ taskId: String, on board: String?) async throws -> KanbanCard {
        try await kanbanChange("kanban.stop", KanbanTaskRequest(board: board, task_id: taskId))
    }

    private func kanbanChange<T: Codable>(_ type: String, _ data: T) async throws -> KanbanCard {
        try await request(type: type, data: data, reply: KanbanChangeResult.self, timeout: 30).task
    }

    /// Direct voice (docs/voice.md §4): replies whose sound is streamed while it's made.
    public private(set) var streamingReplies: Set<String> = []
    /// Streamed sound as it arrives (a hands-free call plays it at once).
    var onVoiceStream: ((VoiceStreamData) -> Void)?

    public func directVoice(for profileId: String) async throws -> DirectVoiceInfo {
        try await request(type: "voice.direct.get", profileId: profileId, data: EmptyData(),
                          reply: DirectVoiceInfo.self, timeout: 30)
    }

    /// Saves the choice; `key` (provider, value) saves a key on the instance ("" clears it).
    public func setDirectVoice(_ settings: DirectVoiceSettings, key: (provider: String, value: String)? = nil,
                               for profileId: String) async throws -> DirectVoiceInfo {
        try await request(type: "voice.direct.set", profileId: profileId,
                          data: DirectVoiceSetData(settings: settings, key: key.map { DirectVoiceKey(provider: $0.provider, value: $0.value) }),
                          reply: DirectVoiceInfo.self, timeout: 30)
    }

    /// A short sample in the chosen direct voice, on the phone.
    public func testDirectVoice(for profileId: String) async throws -> URL {
        let got = try await request(type: "voice.direct.test", profileId: profileId, data: EmptyData(),
                                    reply: DirectVoiceTestResult.self, timeout: 60)
        return try await fileURL(for: got.file)
    }

    /// Voice mode: replies the instance is making into voice notes, by message id (style, and
    /// why their audio can't play, if so).
    @Published public private(set) var voiceReplies: [String: (style: String, problem: String?)] = [:]

    // MARK: - An agent's tools in Lekora chats (docs/agent-tools.md)

    public func agentTools(for profileId: String) async throws -> AgentToolsData {
        try await request(type: "agent.tools.get", profileId: profileId, data: EmptyData(),
                          reply: AgentToolsData.self, timeout: 30)
    }

    public func setAgentTools(_ changes: [String: Bool], for profileId: String) async throws -> AgentToolsData {
        try await request(type: "agent.tools.set", profileId: profileId, data: AgentToolsChange(changes: changes),
                          reply: AgentToolsData.self, timeout: 60)
    }

    private func keep(_ settings: AgentVoiceSettings, for chat: String) {
        for (key, own) in voiceSettings where key != chat && ChatKey.agent(of: key) == ChatKey.agent(of: chat) {
            var shared = settings
            shared.speak = own.speak
            shared.style = own.style
            voiceSettings[key] = shared
        }
        voiceSettings[chat] = settings
        // Asked for by agent (Private): filled in from a chat, silent, until the main chat's own is read.
        let agent = ChatKey.agent(of: chat)
        if agent != chat, voiceSettings[agent] == nil {
            var shared = settings
            shared.speak = AgentVoiceSettings.standard.speak
            shared.style = AgentVoiceSettings.standard.style
            voiceSettings[agent] = shared
        }
    }

    /// Saves a chat's voice settings on the instance (shown here straight away).
    public func setVoiceSettings(_ settings: AgentVoiceSettings, for profileId: String) async throws {
        let before = voiceSettings[profileId]
        voiceSettings[profileId] = settings
        do {
            let saved = try await request(type: "voice.settings.set", profileId: profileId,
                                          data: VoiceSettingsData(settings: settings),
                                          reply: VoiceSettingsData.self, timeout: 15)
            keep(saved.settings, for: profileId)
        } catch {
            voiceSettings[profileId] = before
            throw error
        }
    }

    /// A reply in the agent's Hermes voice: its audio file(s) on the phone, in order.
    public func hermesSpeech(for seq: Int, in profileId: String) async throws -> [URL] {
        let got = try await request(type: "voice.speak", profileId: profileId, data: VoiceSpeakData(seq: seq),
                                    reply: VoiceSpeakResult.self, timeout: 180)
        var urls: [URL] = []
        for file in got.files ?? [got.file] { urls.append(try await fileURL(for: file)) }
        return urls
    }

    /// Personality voice: the words of each spoken part as it arrives, by message id and part.
    @Published public private(set) var liveScripts: [String: [Int: String]] = [:]

    /// Voice mode: spoken parts of replies as they arrive, by message id, in order.
    @Published public private(set) var liveSpeech: [String: [ChatFile]] = [:]

    /// Turns voice mode on or off for an agent (its replies as voice notes; docs/voice.md §2).
    public func setVoiceReplies(_ mode: String, for profileId: String) async throws {
        var settings = voiceSettings[profileId] ?? .standard
        settings.speak = mode
        try await setVoiceSettings(settings, for: profileId)
    }

    /// The space files take on this instance.
    public func filesUsage() async -> FilesUsage? {
        try? await request(type: "files.usage", data: EmptyData(), reply: FilesUsage.self, timeout: 15)
    }

    /// Connection check used by the walking-skeleton tests.
    public func sendPing() async {
        await sendMessage("Ping")
    }

    /// Applies one host text frame to the timeline. Unknown types are ignored.
    func handleIncoming(_ data: Data) {
        let decoder = JSONDecoder()
        guard let header = try? decoder.decode(EnvelopeHeader.self, from: data) else { return }

        // A reply (or error) to a pending request, e.g. profile.create.ack.
        if pendingReplies[header.id] != nil {
            // Private reads its own refusals: they carry how long to wait and how many tries are left.
            if header.type == "error", !privateRequests.contains(header.id), let envelope = try? decoder.decode(Envelope<ErrorData>.self, from: data) {
                resolvePending(header.id, .failure(HostError(code: envelope.data.code, reason: envelope.data.reason)))
            } else {
                resolvePending(header.id, .success(data))
            }
            return
        }

        // Each computer has its own connection: anything addressed to another one is ignored.
        if let from = header.instance_id, let host = savedHost, from != host.instanceId { return }

        // Private keeps to itself: nothing of it reaches the timeline, the cache or the lists (docs/private.md).
        if header.type.hasPrefix("private.") {
            privateStore?.receive(data)
            return
        }

        switch header.type {
        case "voice.reply":
            guard let envelope = try? decoder.decode(Envelope<VoiceReplyData>.self, from: data) else { return }
            let known = voiceReplies[envelope.data.message_id]
            voiceReplies[envelope.data.message_id] = (envelope.data.style, envelope.data.problem ?? known?.problem)
            if envelope.data.streaming == true { streamingReplies.insert(envelope.data.message_id) }
        case "artifact.changed":
            guard let envelope = try? decoder.decode(Envelope<ArtifactChangedData>.self, from: data) else { return }
            artifactVersions[envelope.data.artifact.artifact_id] = envelope.data.artifact.version
        case "schedules.changed":
            lastSchedulesChange = (try? decoder.decode(Envelope<EmptyData>.self, from: data))?.profile_id
            schedulesChanges += 1
        case "projects.changed":
            projectsUnknown = false
            projectChanges += 1
            Task { await loadProjects() }
        case "kanban.changed":
            guard let envelope = try? decoder.decode(Envelope<KanbanChangedData>.self, from: data) else { return }
            lastKanbanChange = envelope.data
            kanbanChanges += 1
        case "voice.stream":
            guard let envelope = try? decoder.decode(Envelope<VoiceStreamData>.self, from: data) else { return }
            if let callChat, let from = envelope.profile_id,
               ChatKey(profileId: from, chatId: envelope.chat_id).raw != callChat { return }  // another chat's
            onVoiceStream?(envelope.data)
        case "live.audio":
            guard let envelope = try? decoder.decode(Envelope<LiveAudioData>.self, from: data) else { return }
            onLiveAudio?(envelope.data.data)
        case "live.event":
            guard let envelope = try? decoder.decode(Envelope<LiveEventData>.self, from: data) else { return }
            onLiveEvent?(envelope.data)
        case "voice.segment":
            guard let envelope = try? decoder.decode(Envelope<VoiceSegmentData>.self, from: data) else { return }
            if let inline = envelope.data.data, cachedFileURL(envelope.data.file) == nil,
               let bytes = Data(base64Encoded: inline) {
                // Came with the segment: kept like a fetched file, so it plays straight away.
                let target = localFileURL(envelope.data.file)
                try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? bytes.write(to: target, options: .atomic)
            }
            var parts = liveSpeech[envelope.data.message_id] ?? []
            // In order: after one that was missed while disconnected, the saved message brings them all.
            if envelope.data.index == parts.count { parts.append(envelope.data.file) }
            liveSpeech[envelope.data.message_id] = parts
            if let script = envelope.data.script {
                var scripts = liveScripts[envelope.data.message_id] ?? [:]
                scripts[envelope.data.index] = script
                liveScripts[envelope.data.message_id] = scripts
            }
        case "voice.settings.changed":
            // Changed on another phone.
            guard let envelope = try? decoder.decode(Envelope<VoiceSettingsData>.self, from: data),
                  let chat = Self.chatKey(envelope.profile_id, envelope.chat_id) else { return }
            keep(envelope.data.settings, for: chat)
        case "status_updates.changed":
            // A chat's Status Updates setting, changed on another phone (docs/status-updates.md).
            guard let envelope = try? decoder.decode(Envelope<StatusUpdatesData>.self, from: data),
                  let chat = Self.chatKey(envelope.profile_id, envelope.chat_id) else { return }
            statusUpdates[chat] = envelope.data.value
            cacheChanged()
        case "instance.changed":
            // Renamed from another phone.
            guard let envelope = try? decoder.decode(Envelope<InstanceNameData>.self, from: data) else { return }
            applyInstanceName(envelope.data.instance_name)
            if let name = envelope.data.user_name { userName = name }
        case "vault.changed":
            vaultChanges += 1  // the Vault screen reads its list again, if it's open
        case "keys.changed":
            keysChanges += 1  // likewise the Keys screen
        case "groups.changed":
            guard let envelope = try? decoder.decode(Envelope<GroupsListData>.self, from: data) else { return }
            applyGroups(envelope.data.groups)
        case "profiles.changed":
            guard let envelope = try? decoder.decode(Envelope<ProfilesChangedData>.self, from: data) else { return }
            agentListArrived(changing: envelope.data.profile_op_running)
            applyProfiles(envelope.data.profiles)
        case "chat.deleted":
            // Deleted on another phone (docs/continuity.md).
            if catchUp == .recent {
                heldMessages.append(data)  // its messages may be held too
                return
            }
            guard let envelope = try? decoder.decode(Envelope<ChatSessionRef>.self, from: data),
                  let profileId = envelope.profile_id else { return }
            chatDeleted(envelope.data.session_id, in: profileId)
            Task { await loadOverview() }
        case "chat.renamed":
            // Renamed on this phone or another (docs/continuity.md).
            guard let envelope = try? decoder.decode(Envelope<ChatRename>.self, from: data),
                  let profileId = envelope.profile_id else { return }
            chatRenamed(envelope.data.session_id, to: envelope.data.title, in: profileId)
        case "replay.done":
            guard let envelope = try? decoder.decode(Envelope<ReplayDoneData>.self, from: data) else { return }
            caughtUp(rev: envelope.data.rev)
        case "chat.updated":
            if catchUp == .recent {
                heldMessages.append(data)  // in step with the messages
                return
            }
            guard let envelope = try? decoder.decode(Envelope<LiveChat>.self, from: data) else { return }
            chatUpdated(envelope.data)
        case "chat.received":
            // It arrived the first time, and was deleted there since.
            guard let envelope = try? decoder.decode(Envelope<ChatReceivedData>.self, from: data) else { return }
            confirm(envelope.data.client_id)
            timeline.removeOutgoing(id: envelope.data.client_id)
        case "chat.message":
            if catchUp == .recent {
                heldMessages.append(data)  // shown together, once all are here
                return
            }
            guard let envelope = try? decoder.decode(Envelope<ChatMessageData>.self, from: data) else { return }
            currentSeq = max(currentSeq, envelope.data.seq)
            if let rev = envelope.data.rev { currentRev = max(currentRev, rev) }
            let profileId = Self.chatKey(envelope.profile_id, envelope.chat_id) ?? activeProfileId
            // Written in one chat and saved in one this phone didn't know (the instance started a new one): follow
            // it there. A message the instance moved to a chat it already has goes alone.
            if hasMultipleChats, envelope.profile_id != nil, let sent = envelope.data.client_id,
               let mine = outbox.first(where: { $0.id == sent }), mine.profileId != profileId, !knowsChat(profileId) {
                moveUnsent(from: mine.profileId, to: profileId)
            }
            timeline.applyIncoming(
                seq: envelope.data.seq,
                profileId: profileId,
                role: envelope.data.role,
                text: envelope.data.text,
                draftId: envelope.data.draft_id,
                clientId: envelope.data.client_id,
                date: envelope.data.date,
                card: envelope.data.card,
                files: envelope.data.files,
                voice: envelope.data.voice,
                transcript: envelope.data.transcript,
                spoken: envelope.data.spoken,
                voicing: envelope.data.voicing,
                voiceProblem: envelope.data.voice_problem,
                voiceKey: envelope.data.voice_key,
                spokenText: envelope.data.spoken_text,
                artifact: envelope.data.artifact,
                about: envelope.data.about,
                review: envelope.data.review,
                session: envelope.data.session,
                delegation: envelope.data.delegation,
                speaker: envelope.data.speaker,
                notice: envelope.data.notice,
                fromApp: envelope.data.from_app
            )
            if let sent = envelope.data.client_id { confirm(sent) }
            chatSaid(profileId, envelope.data)
            if let session = envelope.data.session, envelope.data.seq >= (timeline.newestSeq(for: profileId) ?? 0) {
                // The newest message is in the current conversation (after New Chat, a resume, or Hermes' own reset).
                if currentChat[profileId] != session { currentChat[profileId] = session }
            }
            if profileId == activeProfileId { markActiveChatRead() }
            if envelope.data.role == "system", envelope.data.notice == nil, chatSettings[profileId] != nil {
                refreshSettingsSoon(profileId)  // e.g. a typed /yolo or /reasoning, answered by Hermes
            }
        case "chat.read":
            // Read on another phone.
            guard let envelope = try? decoder.decode(Envelope<ChatReadData>.self, from: data),
                  let profileId = Self.chatKey(envelope.profile_id, envelope.chat_id) else { return }
            if envelope.data.seq > readMarkers[profileId] ?? 0 {
                readMarkers[profileId] = envelope.data.seq
                cacheChanged()
            }
        case "chat.draft":
            guard let envelope = try? decoder.decode(Envelope<ChatDraftData>.self, from: data) else { return }
            onlyWriting = true
            timeline.applyDraft(draftId: envelope.data.draft_id,
                                profileId: Self.chatKey(envelope.profile_id, envelope.chat_id) ?? activeProfileId,
                                text: envelope.data.text, speaker: envelope.data.speaker)
            onlyWriting = false
        case "chat.typing":
            guard let envelope = try? decoder.decode(Envelope<ChatTypingData>.self, from: data) else { return }
            var status = envelope.data.status
            if let speaker = envelope.data.speaker {
                // A group: who is working ("Coder is searching the web…"; docs/group-chats.md).
                let name = agentName(speaker)
                let said = status?.trimmingCharacters(in: .whitespaces) ?? ""
                status = said.hasPrefix("is ") || said.hasPrefix("has ") ? "\(name) \(said)"
                    : said.isEmpty ? "\(name) is thinking…" : "\(name): \(said)"
            }
            setActivity(Self.chatKey(envelope.profile_id, envelope.chat_id) ?? activeProfileId,
                        active: envelope.data.active, status: status)
        case "error":
            guard let envelope = try? decoder.decode(Envelope<ErrorData>.self, from: data) else { return }
            // Errors about a chat.send reuse that message's id.
            if catchUp == .recent, isOnlyHere(envelope.id) {
                heldMessages.append(data)  // the message itself may be held too
            } else if isOnlyHere(envelope.id) {
                fail(envelope.id, reason: envelope.data.reason)
            } else {
                timeline.markFailed(id: envelope.id, reason: envelope.data.reason)
            }
        default:
            break
        }
    }

    private static func chatKey(_ profileId: String?, _ chatId: String?) -> String? {
        profileId.map { ChatKey(profileId: $0, chatId: chatId).raw }
    }

    // MARK: - Background Receive Loop
    private func startReceiveLoop(wsTask: URLSessionWebSocketTask) {
        Task { [weak self] in
            while true {
                do {
                    let message = try await wsTask.receive()
                    guard let self = self, self.webSocketTask === wsTask else { break }
                    self.lastHeard = Date()

                    if case .string(let text) = message,
                       let data = text.data(using: .utf8) {
                        self.handleIncoming(data)
                    }
                } catch {
                    // Only the current socket may change state: an old socket that dies
                    // after a reconnect must not knock the new connection offline.
                    if let self, self.webSocketTask === wsTask {
                        self.handleDisconnection()
                    }
                    break
                }
            }
        }
    }

    private func startHeartbeat() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: heartbeatInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.checkConnection() }
        }
    }

    private func handleDisconnection() {
        connectedVia = nil
        privateStore?.connectionLost()
        failPendingReplies()
        agentActivity = [:]
        liveChats = liveChats.mapValues(Self.atRest)
        heartbeatTimer?.invalidate()
        webSocketTask = nil
        state = .disconnected
    }

    private func failPendingReplies() {
        for id in Array(pendingReplies.keys) {
            resolvePending(id, .failure(HostError(code: "DISCONNECTED", reason: "The connection to the Hermes instance was lost.")))
        }
    }

    private func closeSocket() {
        privateStore?.connectionLost()
        failPendingReplies()
        heartbeatTimer?.invalidate()
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
    }

    /// Stops this client for good without forgetting anything (its computer was paired
    /// again on a new client).
    public func shutDown() {
        saveDraftsNow()
        isShutDown = true
        cacheSaveTask?.cancel()
        cacheSaveTask = nil
        closeSocket()
        state = .disconnected
    }

    // MARK: - The computer's name (docs/multiple-instances.md)

    /// Renames the computer on the host, so every phone sees the new name.
    public func renameInstance(_ name: String) async throws {
        let result = try await request(type: "instance.rename", profileId: nil, data: InstanceRenameData(name: name),
                                       reply: InstanceNameData.self, timeout: 10)
        applyInstanceName(result.instance_name)
    }

    // MARK: - Restarting Hermes (docs/restart.md)

    /// What's running; nil when it can't be asked.
    func restartStatus() async -> HermesRestartReply? {
        try? await request(type: "hermes.restart.status", profileId: nil, data: [String: String](),
                           reply: HermesRestartReply.self, timeout: 5)
    }

    /// Asks Hermes to restart, once what's running is done, or `now`. While one waits, only `now` asks again.
    /// It's back when a hello names another run.
    func restartHermes(now: Bool = false) async throws {
        guard let boot = hermesBoot, isOnline else {
            throw HostError(code: "DISCONNECTED", reason: "Not connected to the Hermes instance.")
        }
        let pending = restartingFrom != nil
        guard !pending || (now && restartWaiting) else { return }
        restartWanted = false
        if pending { restartWaiting = false } else { beginRestart(boot, waiting: !now) }
        do {
            let reply = try await request(type: "hermes.restart", profileId: nil,
                                          data: HermesRestartData(boot: boot, now: now ? true : nil),
                                          reply: HermesRestartReply.self, timeout: 15)
            // No: it has restarted since `boot`.
            if !reply.restarting { endRestart() }
            else if reply.busy == 0 { restartWaiting = false }
        } catch {
            // Dropped before the answer: the next hello says whether it took.
            if (error as? HostError)?.code == "DISCONNECTED" { return }
            if pending { restartWaiting = restartingFrom != nil } else { endRestart() }  // the first one still waits
            throw error
        }
    }

    /// The question after leaving Keys: true once for a change that waits, where a restart can be asked for.
    func takeRestartQuestion() -> Bool {
        guard restartWanted, hermesBoot != nil, restartingFrom == nil, isOnline else { return false }
        restartWanted = false
        return true
    }

    private func restartArrived(_ ack: HelloAckData) {
        let boot = ack.restart == true ? ack.boot : nil
        if let boot, let old = hermesBoot, boot != old { restartWanted = false }  // restarted since the change
        hermesBoot = boot
        if ack.restarting == true, let boot {
            if restartingFrom == nil { beginRestart(boot, waiting: true) }  // asked for elsewhere
            restartOverdue = false
        } else {
            endRestart()  // back, or it was never asked
        }
    }

    private func beginRestart(_ boot: String, waiting: Bool) {
        restartingFrom = boot
        restartWaiting = waiting
        restartOverdue = false
        restartWatch?.cancel()
        restartWatch = Task { [weak self] in
            var lost: Date?
            while !Task.isCancelled {
                guard let self, self.restartingFrom != nil else { return }
                // Connected, Hermes is only waiting for its agents (up to half an hour): not overdue.
                if self.isOnline { lost = nil } else if lost == nil { lost = Date() }
                let overdue = lost.map { Date().timeIntervalSince($0) >= self.restartPatience } ?? false
                if overdue != self.restartOverdue { self.restartOverdue = overdue }
                let pause = min(max(self.restartPatience / 4, 0.02), 2)
                try? await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000))
            }
        }
    }

    private func endRestart() {
        restartWatch?.cancel()
        restartWatch = nil
        if restartingFrom != nil { restartingFrom = nil }
        if restartOverdue { restartOverdue = false }
        if restartWaiting { restartWaiting = false }
    }

    // MARK: - Your name (docs/your-name.md)

    /// What this instance's agents call you: "" when not chosen yet, nil from an older plugin
    /// (or before connecting). Kept on the instance, so a new phone gets it too.
    @Published public private(set) var userName: String?

    public func setUserName(_ name: String) async throws {
        let result = try await request(type: "user.name.set", profileId: nil, data: UserNameSetData(name: name),
                                       reply: UserNameData.self, timeout: 10)
        userName = result.user_name
    }

    /// A hands-free diagnostics line, written to the instance's log (docs/voice.md §3).
    func reportVoiceLog(_ line: String, profileId: String) {
        guard case .connected = state, let wsTask = webSocketTask, let instanceId = savedHost?.instanceId else { return }
        let envelope = addressed("voice.log", for: profileId, instanceId: instanceId,
                                data: VoiceLogData(line: String(line.prefix(300))))
        Task { [weak self] in try? await self?.send(envelope, on: wsTask) }
    }

    /// A hands-free turn's timing, written to the instance's log next to its own (docs/voice.md §3).
    func reportVoiceTiming(_ timing: VoiceTimingData, profileId: String) {
        guard case .connected = state, let wsTask = webSocketTask, let instanceId = savedHost?.instanceId else { return }
        let envelope = addressed("voice.timing", for: profileId, instanceId: instanceId, data: timing)
        Task { [weak self] in try? await self?.send(envelope, on: wsTask) }
    }

    /// The instance's current addresses replace the saved ones (the route in use stays first), so a new
    /// home address or turning on Tailscale never needs pairing again (docs/tailscale.md).
    private func applyEndpoints(_ current: [String]?) {
        guard var host = savedHost, let current, !current.isEmpty else { return }
        let own = host.ownEndpoint.map { [$0] } ?? []  // it only knows its own addresses, not yours
        let updated = SavedHost.orderedEndpoints(preferred: nil, own, activeURL.map { [$0.absoluteString] } ?? [], current)
        guard updated != host.endpoints else { return }
        host.endpoints = updated
        try? host.saveEndpoints(to: keychain)
        savedHost = host
    }

    private func applyInstanceName(_ name: String) {
        guard var host = savedHost, !name.isEmpty, host.instanceName != name else { return }
        host.instanceName = name
        try? host.saveName(to: keychain)
        savedHost = host
        if case .connected(_, let profileName) = state { state = .connected(instanceName: name, profileName: profileName) }
    }

    /// Drops the connection but keeps the saved host, so the app can reconnect later.
    public func disconnect() {
        closeSocket()
        state = .disconnected
    }
}

/// An agent at work, as shown by the "thinking…" indicator.
public struct AgentActivity: Equatable {
    /// What it's doing, when Hermes says ("Searching the web…").
    public let status: String?
    /// When it started working (kept across pings).
    public let since: Date
    let token: UUID
}

/// A new chat would stop what the agent is doing: ask the user first (`GatewayClient.startNewChat`).
public struct NewChatWouldStopWork: LocalizedError {
    public init() {}
    public var errorDescription: String? { "The agent is still working. A new chat stops what it's doing." }
}

/// How Private's requests leave the phone. It holds the client weakly: Private doesn't keep a computer alive.
@MainActor
private final class GatewayPrivateTransport: PrivateTransport {
    private weak var gateway: GatewayClient?

    init(_ gateway: GatewayClient) { self.gateway = gateway }

    var instanceId: String? { gateway?.savedHost?.instanceId }
    var phoneKeys: any PrivatePhoneKeyStore { gateway?.privatePhoneKeys ?? InMemoryPrivatePhoneKeys() }

    func sendPrivate<T: Codable, R: Codable>(type: String, data: T, reply: R.Type, timeout: Double) async throws -> R {
        guard let gateway else { throw PrivateError.disconnected }
        return try await gateway.privateRequest(type: type, data: data, reply: reply, timeout: timeout)
    }
}

/// A `private.*` refusal.
private struct PrivateRefusal: Codable {
    let code: String
    let reason: String
    var wait_seconds: Int? = nil
    var tries_left: Int? = nil
}
