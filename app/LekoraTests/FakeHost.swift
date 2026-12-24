import Foundation
import Network
@testable import Lekora

/// A tiny local WebSocket server that answers like the Lekora host plugin
/// (pair.request, hello, chat.send), for testing the app's connection flow.
final class FakeHost: @unchecked Sendable {
    let instanceId: String
    /// The computer's name; `instance.rename` changes it (docs/multiple-instances.md).
    var instanceName: String
    /// What the agents call the user (docs/your-name.md); nil acts like an older plugin.
    var userName: String? = ""
    /// Sends everything as if from this other computer (to check the app ignores it).
    var pretendInstanceId: String?
    let validPairingToken = "pair_ok"
    let acceptedDeviceToken = "tok_good"
    /// The agents (Hermes profiles) this host offers, in order.
    var profiles: [[String: String]] = [["profile_id": "assistant", "name": "Assistant", "avatar": "sparkles"]]
    /// Messages the host has stored, replayed after `hello` when newer than `last_seq`.
    var history: [(seq: Int, role: String, text: String, profile: String)] = [
        (1, "user", "Hello from earlier", "assistant"),
        (2, "assistant", "Hi! Welcome back.", "assistant"),
    ]

    /// Chat history (docs/chat-history.md). A message's change number is 10 × its seq until
    /// corrected; a correction takes the next number.
    var corrections: [Int: Int] = [:]
    /// Read markers per agent, as the plugin keeps them.
    var readMarkers: [String: Int] = [:]
    /// Each agent's newest N messages for a phone with no cache ("recent" replay).
    var recentLimit = 50
    /// Answer `hello` like a host from before chat history (no rev / replay / read).
    var legacyHello = false
    /// Every message carries this `at` time, like current hosts; nil = a host from before times.
    var messageTime: String? = "2026-11-08T12:00:00Z"

    /// The routing saved by models.routing.set (docs/model-picker.md).
    var routing: [String: Any] = ["mode": "balanced", "hosts": []]

    /// Hearing replies (docs/voice.md §2).
    var voiceSettings: [String: Any] = ["speak": "off", "engine": "iphone", "rate": 0.5]
    var hermesVoiceAvailable = true

    /// An agent's tools in Lekora chats (docs/agent-tools.md).
    var enabledTools: Set<String> = ["web", "file"]

    func toolsData() -> [String: Any] {
        ["toolsets": ["web", "file", "kanban"].map { ["key": $0, "label": $0.capitalized, "description": "", "enabled": enabledTools.contains($0)] },
         "elsewhere": ["telegram": ["file", "kanban", "web"]],
         "lekora_skill": "on"]
    }

    /// Voice mode: a reply is being made into a voice note (or why its audio can't play).
    func sendVoiceReply(messageId: String, style: String, problem: String? = nil, profile: String) {
        var data: [String: Any] = ["message_id": messageId, "style": style]
        if let problem { data["problem"] = problem }
        lock.lock(); let open = connections.filter { $0.state == .ready }; lock.unlock()
        for connection in open { send(type: "voice.reply", data: data, profileId: profile, on: connection) }
    }

    /// Past chats (docs/chats.md).
    var currentChat = "s_now"
    var chats: [[String: Any]] = []
    var chatHistory: [String: [[String: Any]]] = [:]
    /// Chats everywhere (docs/continuity.md, protocol.md §30): each agent's latest and recent
    /// chats for `chats.overview`, every agent's chats for `chats.search`, and continuity.
    var overview: [[String: Any]] = []
    var everyChat: [[String: Any]] = []
    /// nil: `hello.ack` leaves `continuity_allowed` out (an older plugin).
    var continuityAllowed: Bool?
    /// Conversations from another app: continuing one needs continuity allowed.
    var otherAppSessions: Set<String> = []
    /// Conversations Hermes refuses to resume, with its words.
    var refusedSessions: [String: String] = [:]
    /// Deleting chats (owner, 2026-12-23): what was asked, and chats Hermes refuses to delete
    /// (a turn is running in them), with the plugin's words.
    var deletedSessions: [(profile: String?, session: String)] = []
    var activeSessions: [String: String] = [:]

    /// Another phone deleted a chat.
    func sendChatDeleted(_ sessionId: String, profile: String) {
        lock.lock(); let open = connections.filter { $0.state == .ready }; lock.unlock()
        for connection in open { send(type: "chat.deleted", data: ["session_id": sessionId], profileId: profile, on: connection) }
    }

    /// Renaming chats (owner, 2026-12-24): names Hermes refuses, with the plugin's plain words.
    var refusedTitles: [String: String] = [:]

    /// Another phone renamed a chat.
    func sendChatRenamed(_ sessionId: String, title: String, profile: String) {
        lock.lock(); let open = connections.filter { $0.state == .ready }; lock.unlock()
        for connection in open {
            send(type: "chat.renamed", data: ["session_id": sessionId, "title": title], profileId: profile, on: connection)
        }
    }

    /// `chats.list` as §30 describes it: filtered, searched and paged.
    private func chatsPage(_ data: [String: Any]) -> [String: Any] {
        let includeAutomated = data["include_automated"] as? Bool ?? false
        let query = (data["query"] as? String)?.lowercased()
        let before = data["before"] as? Double
        let limit = data["limit"] as? Int ?? 50
        func when(_ chat: [String: Any]) -> Double { chat["last_at"] as? Double ?? chat["started_at"] as? Double ?? 0 }
        var found = chats.filter { includeAutomated || !($0["automated"] as? Bool ?? false) }
        if let query {
            found = found.compactMap { chat in
                let words = [chat["title"], chat["preview"]].compactMap { $0 as? String }
                guard let hit = words.first(where: { $0.lowercased().contains(query) }) else { return nil }
                var chat = chat
                chat["match"] = hit
                return chat
            }
        }
        let sort = query == nil ? data["sort"] as? String ?? "recent" : "recent"
        if sort == "messages" || sort == "cost" {
            let key = sort == "cost" ? "cost" : "messages"
            func size(_ chat: [String: Any]) -> Double { (chat[key] as? Double) ?? Double(chat[key] as? Int ?? 0) }
            found.sort { size($0) != size($1) ? size($0) > size($1) : when($0) > when($1) }
            let offset = data["offset"] as? Int ?? 0
            let page = Array(found.dropFirst(offset).prefix(limit))
            return ["current": currentChat, "chats": page, "more": found.count > offset + limit]
        }
        if let before { found = found.filter { when($0) < before } }
        found.sort { when($0) > when($1) }
        return ["current": currentChat, "chats": Array(found.prefix(limit)), "more": found.count > limit]
    }

    /// Schedules (docs/scheduler.md): jobs as the plugin sends them (each with `profile_id`).
    var scheduleJobs: [[String: Any]] = []

    func sendSchedulesChanged(profile: String) {
        lock.lock(); let open = connections.filter { $0.state == .ready }; lock.unlock()
        for connection in open { send(type: "schedules.changed", data: [:], profileId: profile, on: connection) }
    }

    private func scheduleJob(_ fields: [String: Any], id: String, profile: String) -> [String: Any] {
        let text = fields["schedule"] as? String ?? ""
        return ["id": id, "profile_id": profile, "name": fields["name"] ?? NSNull(), "prompt": fields["prompt"] ?? "",
                "schedule": ["kind": text.hasPrefix("every") ? "interval" : "cron", "display": text, "expr": text,
                             "minutes": text == "every 2h" ? 120 as Any : NSNull() as Any],
                "state": "scheduled", "enabled": true, "next_run_at": "2026-11-18T09:00:00-06:00",
                "deliver": (fields["deliver"] as? String).map { $0 == "lekora" ? "lekora:" + profile : $0 } ?? "lekora:" + profile,
                "repeat": ["times": fields["repeat"] ?? NSNull(), "completed": 0], "model": fields["model"] ?? NSNull(),
                "skills": fields["skills"] ?? [], "script": false]
    }

    /// The board (docs/kanban.md): its tasks (card fields), and comments per task.
    var kanbanTasks: [[String: Any]] = []
    var kanbanComments: [String: [[String: Any]]] = [:]
    var kanbanMoves: [String: [String]] = ["todo": ["ready", "archived"], "ready": ["todo", "blocked", "done", "archived"],
                                           "running": ["ready", "blocked", "archived"], "blocked": ["ready", "archived"],
                                           "done": ["ready", "archived"], "archived": ["todo"]]

    /// Something changed on the board elsewhere (an agent, Hermes).
    func sendKanbanChanged(_ taskIds: [String]) {
        lock.lock(); let open = connections.filter { $0.state == .ready }; lock.unlock()
        for connection in open { send(type: "kanban.changed", data: ["board": "default", "task_ids": taskIds], on: connection) }
    }

    private func kanbanCard(_ id: String) -> [String: Any]? {
        guard var card = kanbanTasks.first(where: { $0["id"] as? String == id }) else { return nil }
        card["comments"] = kanbanComments[id]?.count ?? 0
        card["waits_on"] = card["waits_on"] ?? 0
        card["priority"] = card["priority"] ?? 0
        return card
    }

    private func updateKanban(_ id: String, _ change: (inout [String: Any]) -> Void) -> [String: Any]? {
        guard let index = kanbanTasks.firstIndex(where: { $0["id"] as? String == id }) else { return nil }
        change(&kanbanTasks[index])
        return kanbanCard(id)
    }

    /// Artifacts (docs/artifacts.md): id, title, kind, versions (contents, oldest first).
    var artifacts: [[String: Any]] = []

    func artifactCard(_ artifact: [String: Any]) -> [String: Any] {
        ["artifact_id": artifact["artifact_id"] ?? "", "title": artifact["title"] ?? "", "kind": artifact["kind"] ?? "text",
         "version": (artifact["versions"] as? [String])?.count ?? 1]
    }

    func announceArtifactChange(_ artifactId: String, version: Int, profile: String) {
        lock.lock(); let open = connections.filter { $0.state == .ready }; lock.unlock()
        for connection in open {
            send(type: "artifact.changed", data: ["artifact": ["artifact_id": artifactId, "title": "t", "kind": "html", "version": version]],
                 profileId: profile, on: connection)
        }
    }

    /// Direct voice (docs/voice.md §4).
    var directVoice: [String: Any] = [
        "source": "auto",
        "fish": ["voice_id": "", "model": "s2.1-pro", "speed": 1.0],
        "elevenlabs": ["voice_id": "", "model_id": "eleven_flash_v2_5"],
        "openai": ["base_url": "https://api.openai.com/v1", "model": "gpt-4o-mini-tts", "voice": "alloy"],
    ]
    var directKeys: [String: String] = ["fish": "FISH_API_KEY", "elevenlabs": "", "openai": ""]

    func sendVoiceStream(messageId: String, index: Int, chunk: Int, pcm: Data, profile: String, streamingReply: Bool = true) {
        lock.lock(); let open = connections.filter { $0.state == .ready }; lock.unlock()
        for connection in open {
            if streamingReply, chunk == 0, index == 0 {
                send(type: "voice.reply", data: ["message_id": messageId, "style": "tts", "streaming": true],
                     profileId: profile, on: connection)
            }
            send(type: "voice.stream", data: ["message_id": messageId, "index": index, "chunk": chunk, "rate": 24000,
                                              "data": pcm.base64EncodedString()], profileId: profile, on: connection)
        }
    }

    /// Voice mode: a spoken part of a reply, as the plugin streams it.
    func sendVoiceSegment(messageId: String, index: Int, file: [String: Any], profile: String, inline: Data? = nil) {
        var data: [String: Any] = ["message_id": messageId, "index": index, "file": file]
        if let inline { data["data"] = inline.base64EncodedString() }
        lock.lock(); let open = connections.filter { $0.state == .ready }; lock.unlock()
        for connection in open {
            send(type: "voice.segment", data: data, profileId: profile, on: connection)
        }
    }

    /// The voice settings changed on another phone.
    func changeVoiceElsewhere(_ settings: [String: Any], profile: String) {
        voiceSettings = settings
        lock.lock(); let open = connections.filter { $0.state == .ready }; lock.unlock()
        for connection in open {
            send(type: "voice.settings.changed", data: ["settings": settings], profileId: profile, on: connection)
        }
    }

    /// Files (docs/files.md): what was uploaded, by id; pieces of this size.
    var storedFiles: [String: (meta: [String: Any], data: Data)] = [:]
    var fileChunk = 4
    var failUploads = false
    /// The file ids each chat.send carried.
    var sentFiles: [[String]] = []

    /// Adds a file as if the agent had sent it.
    func storeFile(_ data: Data, name: String, mime: String) -> [String: Any] {
        let fileId = "f_\(storedFiles.count + 1)"
        let kind = ["image", "video", "audio"].first { mime.hasPrefix($0 + "/") } ?? "document"
        let meta: [String: Any] = ["file_id": fileId, "name": name, "mime": mime, "size": data.count, "kind": kind]
        storedFiles[fileId] = (meta, data)
        return meta
    }

    /// What settings.get answers (docs/chat-settings.md); settings.set changes it like Hermes would.
    var chatSettings: [String: Any] = [
        "model": ["model": "anthropic/claude-opus-5-5", "provider": "openrouter", "this_chat": false],
        "reasoning": ["effort": "medium", "this_chat": false], "show_reasoning": false, "fast": "normal",
        "yolo": false, "approvals": "manual", "title": "Ramen plans",
        "personality": ["current": "none", "options": [["name": "pirate", "description": "Talk like a pirate"]]],
        "usage": ["context_tokens": 50000, "context_length": 200000, "cost_usd": 0.42],
    ]

    /// What commands.list answers (docs/slash-commands.md).
    var slashCommands: [[String: Any]] = [
        ["name": "new", "description": "Start a new session", "args": "", "choices": [], "aliases": ["reset"],
         "group": "hermes", "category": "Session"],
        ["name": "approvals", "description": "Approval mode", "args": "[manual|smart|off]",
         "choices": ["manual", "smart", "off"], "aliases": [], "group": "hermes", "category": "Configuration"],
    ]

    /// Cards by seq (docs/prompts.md), and every prompt.respond received.
    var cards: [Int: [String: Any]] = [:]
    var asksBeforeNewChat = false
    /// What the fake Hermes says about an answered card: nil = accept it.
    var respondStatusOverride: String?
    /// The Model button's list (model.picker); nil: Hermes answers with `modelPickerRefusal`.
    var modelPickerCard: [String: Any]?
    var modelPickerRefusal = "Agent is running — wait or /stop first, then switch models."
    /// Model button lists still open on the host, by card id.
    var buttonPickers: [String: [String: Any]] = [:]

    func rev(of seq: Int) -> Int { corrections[seq] ?? seq * 10 }
    /// Live calls (docs/live-calls.md).
    var liveEngine = "agent"
    var liveAudioReceived = 0

    /// The instance's current addresses, sent with hello.ack (docs/tailscale.md).
    var helloEndpoints: [String]?

    /// MCP servers across agents (docs/mcp.md).
    var mcpServers: [[String: Any]] = [["name": "deepwiki", "description": "Public repos", "source": "catalog", "kind": "url",
                                        "url": "https://mcp.deepwiki.com/mcp", "auth": "none",
                                        "agents": [["profile_id": "default", "enabled": true, "tools": "all"]]]]

    /// An agent's skills (docs/skills.md).
    var skillList: [[String: Any]] = [["name": "golf", "description": "My golf notes", "source": "local", "enabled": true, "essential": false],
                                      ["name": "hermes-agent", "description": "How Hermes works", "source": "builtin", "enabled": true, "essential": true]]

    /// Every analytics.get received (docs/analytics.md).
    var analyticsAsked: [[String: Any]] = []

    /// Group chats (docs/group-chats.md), as the host lists them.
    var groups: [[String: Any]] = []

    /// Another phone changed the groups.
    func announceGroups() {
        lock.lock(); let open = connections.filter { $0.state == .ready }; lock.unlock()
        for connection in open { send(type: "groups.changed", data: ["groups": groups], on: connection) }
    }

    /// Something the host sends (not a reply), to every phone.
    func push(type: String, data: [String: Any], profile: String? = nil) {
        lock.lock(); let open = connections.filter { $0.state == .ready }; lock.unlock()
        for connection in open { send(type: type, data: data, profileId: profile, on: connection) }
    }

    /// Helpers cards' working helpers by seq, for delegation.stop (docs/delegation.md).
    var helpersStoppable: [Int: [String]] = [:]

    /// The agent says something now.
    @discardableResult
    func say(profile: String, text: String) -> Int {
        let seq = (history.last?.seq ?? 0) + 1
        history.append((seq, "assistant", text, profile))
        broadcast(seq: seq)
        return seq
    }

    /// An agent asks for permission (an approval card) or asks a question.
    @discardableResult
    func ask(profile: String, card: [String: Any], role: String, text: String) -> Int {
        let seq = (history.last?.seq ?? 0) + 1
        history.append((seq, role, text, profile))
        cards[seq] = card
        broadcast(seq: seq)
        return seq
    }

    private func broadcast(seq: Int) {
        guard let event = history.first(where: { $0.seq == seq }) else { return }
        lock.lock(); let open = connections.filter { $0.state == .ready }; lock.unlock()
        for connection in open {
            send(type: "chat.message", data: messageData(event), profileId: event.profile, on: connection)
        }
    }

    /// The card changes state (answered elsewhere, timed out…).
    func updateCard(seq: Int, _ changes: [String: Any]) {
        guard var card = cards[seq] else { return }
        for (key, value) in changes { card[key] = value }
        cards[seq] = card
        corrections[seq] = currentRev + 1
        broadcast(seq: seq)
    }
    var currentRev: Int { history.map { rev(of: $0.seq) }.max() ?? 0 }

    private func messageData(_ event: (seq: Int, role: String, text: String, profile: String)) -> [String: Any] {
        var data: [String: Any] = ["seq": event.seq, "role": event.role, "text": event.text, "rev": rev(of: event.seq)]
        if let card = cards[event.seq] { data["card"] = card }
        if let files = messageFiles[event.seq] { data["files"] = files }
        if let voice = messageVoice[event.seq] { data["voice"] = voice }
        if let transcript = transcripts[event.seq] { data["transcript"] = transcript }
        if let notice = notices[event.seq] { data["notice"] = notice }
        if let messageTime { data["at"] = messageTime }
        return data
    }

    // MARK: Status Updates (docs/status-updates.md)

    /// Hermes' notices among saved messages: their group, by seq.
    var notices: [Int: String] = [:]
    /// Each chat's setting as the plugin keeps it (sent with hello.ack when set); every change asked for.
    var statusUpdates: [String: String]?
    var statusUpdateChanges: [(chat: String, value: String)] = []

    /// One of Hermes' notices arrives (role "system", tagged with its group).
    func sendNotice(_ text: String, group: String, profile: String = "assistant") {
        let seq = (history.last?.seq ?? 0) + 1
        history.append((seq, "system", text, profile))
        notices[seq] = group
        broadcast(seq: seq)
    }

    /// The plugin recognised a saved message as one of Hermes' notices: resent as a system line.
    func retagAsNotice(seq: Int, group: String) {
        guard let index = history.firstIndex(where: { $0.seq == seq }) else { return }
        history[index].role = "system"
        notices[seq] = group
        corrections[seq] = currentRev + 1
        broadcast(seq: seq)
    }

    /// The setting changed on another phone.
    func changeStatusUpdatesElsewhere(_ value: String, chat: String) {
        statusUpdates = (statusUpdates ?? [:]).merging([chat: value]) { $1 }
        lock.lock(); let open = connections.filter { $0.state == .ready }; lock.unlock()
        for connection in open {
            send(type: "status_updates.changed", data: ["value": value], profileId: chat, on: connection)
        }
    }

    /// Voice notes (docs/voice.md): details by seq, every voice chat.send, transcripts by seq.
    var messageVoice: [Int: [String: Any]] = [:]
    var sentVoice: [[String: Any]] = []
    var transcripts: [Int: String] = [:]

    /// Hermes transcribed the voice note `seq`: resent with its transcript and a new rev.
    func transcribe(seq: Int, _ text: String) {
        transcripts[seq] = text
        corrections[seq] = currentRev + 1
        broadcast(seq: seq)
    }

    /// Files on saved messages, by seq.
    var messageFiles: [Int: [[String: Any]]] = [:]

    /// The agent sends files now.
    func sendFiles(profile: String, files: [[String: Any]], text: String = "") {
        let seq = (history.last?.seq ?? 0) + 1
        history.append((seq, "assistant", text, profile))
        messageFiles[seq] = files
        broadcast(seq: seq)
    }

    /// Any message as the plugin sends it (fields as given), to every phone.
    func pushMessage(_ data: [String: Any], profile: String) {
        lock.lock(); let open = connections.filter { $0.state == .ready }; lock.unlock()
        for connection in open { send(type: "chat.message", data: data, profileId: profile, on: connection) }
    }

    /// An agent corrects a saved message (e.g. while the phone is away).
    func correct(seq: Int, text: String) {
        guard let index = history.firstIndex(where: { $0.seq == seq }) else { return }
        let newRev = currentRev + 1
        history[index].text = text
        corrections[seq] = newRev
        lock.lock(); let open = connections.filter { $0.state == .ready }; lock.unlock()
        for connection in open {
            send(type: "chat.message", data: messageData(history[index]), profileId: history[index].profile, on: connection)
        }
    }

    /// Another phone read an agent's chat.
    func readElsewhere(profile: String, seq: Int) {
        readMarkers[profile] = seq
        lock.lock(); let open = connections.filter { $0.state == .ready }; lock.unlock()
        for connection in open {
            send(type: "chat.read", data: ["seq": seq], profileId: profile, on: connection)
        }
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "app.lekora.tests.fakehost")
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var _received: [[String: Any]] = []
    private(set) var port: UInt16 = 0
    /// Set once the app's Forget Host revoked the device; later unpairs are rejected.
    var unpaired = false
    /// Makes the next profile.delete fail like a failed backup.
    var failNextDelete = false
    /// Set to stop answering profile.create (to test the phone's timeout and disconnect handling).
    var ignoreCreates = false

    /// Streams a reply like the plugin does: typing, growing drafts, then the saved message
    /// linked to the draft. `seal: false` leaves it as a draft (a turn that ends unsealed).
    func streamReply(profile: String, words: [String], status: String? = nil, seal: Bool = true,
                     draftId: String = "live-test") {
        lock.lock(); let open = connections.filter { $0.state == .ready }; lock.unlock()
        var typing: [String: Any] = ["active": true]
        if let status { typing["status"] = status }
        var text = ""
        for connection in open {
            send(type: "chat.typing", data: typing, profileId: profile, on: connection)
        }
        for word in words {
            text = text.isEmpty ? word : text + " " + word
            for connection in open {
                send(type: "chat.draft", data: ["draft_id": draftId, "text": text], profileId: profile, on: connection)
            }
        }
        guard seal else { return }
        let seq = (history.last?.seq ?? 0) + 1
        history.append((seq, "assistant", text, profile))
        for connection in open {
            send(type: "chat.message", data: ["seq": seq, "role": "assistant", "text": text, "draft_id": draftId,
                                              "rev": rev(of: seq)],
                 profileId: profile, on: connection)
            send(type: "chat.typing", data: ["active": false], profileId: profile, on: connection)
        }
    }

    /// Like the plugin's `profiles.changed`: every live connection hears about agent changes.
    /// Renamed from another phone: tell every connected phone.
    func renameElsewhere(_ name: String) {
        instanceName = name
        lock.lock(); let open = connections.filter { $0.state == .ready }; lock.unlock()
        for connection in open { send(type: "instance.changed", data: ["instance_name": name], on: connection) }
    }

    func userNameElsewhere(_ name: String) {
        userName = name
        lock.lock(); let open = connections.filter { $0.state == .ready }; lock.unlock()
        for connection in open {
            send(type: "instance.changed", data: ["instance_name": instanceName, "user_name": name], on: connection)
        }
    }

    func broadcastProfiles() {
        lock.lock(); let open = connections; lock.unlock()
        for connection in open where connection.state == .ready {
            send(type: "profiles.changed", data: ["profiles": profiles], on: connection)
        }
    }

    var endpoint: String { "ws://127.0.0.1:\(port)" }

    /// Every envelope the app sent, in order.
    var received: [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return _received
    }

    func received(type: String) -> [[String: Any]] {
        received.filter { $0["type"] as? String == type }
    }

    init(instanceId: String = "inst_test", instanceName: String = "Test Host") throws {
        self.instanceId = instanceId
        self.instanceName = instanceName
        let parameters = NWParameters.tcp
        let webSocket = NWProtocolWebSocket.Options()
        webSocket.autoReplyPing = true  // the app's route probe is a WebSocket ping
        parameters.defaultProtocolStack.applicationProtocols.insert(webSocket, at: 0)
        listener = try NWListener(using: parameters, on: .any)
    }

    func start() async throws {
        port = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            let once = OnceFlag()
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    if once.claim() { continuation.resume(returning: listener.port?.rawValue ?? 0) }
                case .failed(let error):
                    if once.claim() { continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
        lock.lock()
        let open = connections
        connections.removeAll()
        lock.unlock()
        open.forEach { $0.cancel() }
    }

    // MARK: - Connection handling

    private func accept(_ connection: NWConnection) {
        lock.lock(); connections.append(connection); lock.unlock()
        connection.start(queue: queue)
        receive(on: connection)
    }

    private func receive(on connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self, error == nil else { return }
            if let data, !data.isEmpty,
               let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                self.lock.lock(); self._received.append(json); self.lock.unlock()
                self.respond(to: json, on: connection)
            }
            self.receive(on: connection)
        }
    }

    private func respond(to message: [String: Any], on connection: NWConnection) {
        let id = message["id"] as? String
        let data = message["data"] as? [String: Any] ?? [:]

        switch message["type"] as? String {
        case "pair.request":
            guard data["pairing_token"] as? String == validPairingToken else {
                send(error: "TOKEN_INVALID", reason: "Pairing code is invalid or already used", id: id, on: connection, close: true)
                return
            }
            send(type: "pair.response", id: id, data: [
                "status": "ok", "proto_version": 1,
                "device_id": "dev_1", "device_token": acceptedDeviceToken,
                "instance_name": instanceName, "endpoints": [endpoint],
            ], on: connection)

        case "hello":
            guard data["device_token"] as? String == acceptedDeviceToken else {
                send(error: "AUTH_FAILED", reason: "Invalid or revoked device token", id: id, on: connection, close: true)
                return
            }
            let lastSeq = data["last_seq"] as? Int ?? 0
            var ack: [String: Any] = [
                "status": "ok", "current_seq": history.last?.seq ?? 0, "instance_name": instanceName,
                "profiles": profiles,
            ]
            if let userName { ack["user_name"] = userName }
            var replay = history.filter { $0.seq > lastSeq }
            if !legacyHello, let sinceRev = data["since_rev"] as? Int {
                if sinceRev > 0 {
                    ack["replay"] = "changes"
                    replay = history.filter { rev(of: $0.seq) > sinceRev }.sorted { rev(of: $0.seq) < rev(of: $1.seq) }
                } else {
                    ack["replay"] = "recent"
                    let ids = Set(history.map(\.profile))
                    let keep = Set(ids.flatMap { id in history.filter { $0.profile == id }.suffix(recentLimit).map(\.seq) })
                    replay = history.filter { keep.contains($0.seq) }
                }
                ack["rev"] = currentRev
                if messageTime != nil { ack["message_times"] = true }
                ack["read"] = Dictionary(uniqueKeysWithValues: profiles.compactMap { $0["profile_id"] }.map { ($0, readMarkers[$0] ?? 0) })
            }
            if let helloEndpoints { ack["endpoints"] = helloEndpoints }
            if let statusUpdates { ack["status_updates"] = statusUpdates }
            if let continuityAllowed { ack["continuity_allowed"] = continuityAllowed }
            send(type: "hello.ack", id: id, data: ack, on: connection)
            for event in replay {
                send(type: "chat.message", data: legacyHello ? ["seq": event.seq, "role": event.role, "text": event.text] : messageData(event),
                     profileId: event.profile, on: connection)
            }

        case "history.fetch":
            let profile = message["profile_id"] as? String ?? ""
            let before = data["before_seq"] as? Int ?? Int.max
            let limit = data["limit"] as? Int ?? 100
            let older = history.filter { $0.profile == profile && $0.seq < before }
            let page = older.suffix(limit)
            send(type: "history.page", id: id, data: [
                "messages": page.map { messageData($0) }, "has_more": older.count > page.count,
            ], profileId: profile, on: connection)

        case "models.catalog":
            send(type: "models.catalog.result", id: id, data: [
                "provider": data["provider"] as? String ?? "", "complete": true,
                "models": [["id": "deepseek/v4", "name": "DeepSeek V4", "maker": "deepseek", "maker_name": "DeepSeek",
                            "created": 2, "context": 1048576, "input": 0.08, "output": 0.5, "free": false,
                            "reasoning": true, "vision": true],
                           ["id": "meta/llama:free", "name": "Llama", "maker": "meta", "maker_name": "Meta",
                            "created": 1, "context": 131072, "input": 0, "output": 0, "free": true]]],
                 profileId: message["profile_id"] as? String, on: connection)

        case "models.hosts":
            send(type: "models.hosts.result", id: id, data: [
                "model": data["model"] as? String ?? "",
                "hosts": [["name": "Wafer", "tag": "wafer/us", "input": 0.038, "output": 0.5, "quantization": "mxfp4", "uptime": 99.7]],
                "routing": routing], profileId: message["profile_id"] as? String, on: connection)

        case "models.routing.set":
            routing = ["mode": data["mode"] as? String ?? "", "hosts": data["hosts"] as? [String] ?? []]
            var reply = routing
            reply["backup"] = "/home/x/.hermes/lekora-backups/config/bruce/config.yaml.20261109-120000"
            send(type: "models.routing.set.result", id: id, data: reply,
                 profileId: message["profile_id"] as? String, on: connection)

        case "user.name.set":
            userName = data["name"] as? String ?? ""
            send(type: "user.name.set.result", id: id, data: ["user_name": userName ?? ""], on: connection)

        case "instance.rename":
            instanceName = data["name"] as? String ?? instanceName
            send(type: "instance.rename.result", id: id, data: ["instance_name": instanceName], on: connection)

        case "settings.get":
            send(type: "settings.get.result", id: id, data: chatSettings,
                 profileId: message["profile_id"] as? String, on: connection)

        case "settings.set":
            let key = data["key"] as? String ?? ""
            if key == "fast", let mode = data["value"] as? String, !["normal", "fast", "auto", "ultrafast"].contains(mode) {
                send(type: "error", id: id, data: ["code": "INVALID_SETTING", "reason": "Unknown fast mode"],
                     profileId: message["profile_id"] as? String, on: connection)
                break
            }
            if let value = data["value"], ["yolo", "fast", "approvals", "show_reasoning"].contains(key) {
                chatSettings[key] = value
            }
            send(type: "settings.set.result", id: id, data: ["key": key, "command": "/\(key)"],
                 profileId: message["profile_id"] as? String, on: connection)

        case "settings.action":
            let action = data["action"] as? String ?? ""
            send(type: "settings.action.result", id: id, data: ["action": action, "command": "/\(action)"],
                 profileId: message["profile_id"] as? String, on: connection)
            if action == "new", asksBeforeNewChat {  // Hermes' "Confirm /new" card
                let seq = (history.map(\.seq).max() ?? 0) + 1
                cards[seq] = ["kind": "confirm", "id": "c_new\(seq)", "status": "pending", "title": "/new",
                              "description": "This starts a fresh session.", "choices": ["once", "always", "cancel"]]
                history.append((seq: seq, role: "confirm", text: "/new", profile: message["profile_id"] as? String ?? "default"))
                broadcast(seq: seq)
            }

        case "commands.list":
            send(type: "commands.list.result", id: id,
                 data: ["commands": slashCommands, "fingerprint": "f\(slashCommands.count)"],
                 profileId: message["profile_id"] as? String, on: connection)

        case "model.picker":
            // The Model button (docs/model-picker.md): the list for this phone only, never in the chat.
            if let card = modelPickerCard {
                buttonPickers[card["id"] as? String ?? ""] = card
                send(type: "model.picker.result", id: id, data: ["card": card],
                     profileId: message["profile_id"] as? String, on: connection)
            } else {
                send(error: "UNAVAILABLE", reason: modelPickerRefusal, id: id, on: connection, close: false)
            }

        case "prompt.respond":
            let cardId = data["card_id"] as? String ?? ""
            if buttonPickers[cardId] != nil {
                buttonPickers[cardId] = nil  // chosen or put away: the host forgets it
                let status = data["cancel"] as? Bool == true ? "closed" : "chosen"
                send(type: "prompt.respond.ack", id: id, data: ["card_id": cardId, "status": status], on: connection)
                return
            }
            guard let seq = cards.first(where: { $0.value["id"] as? String == cardId })?.key else {
                send(error: "UNKNOWN_CARD", reason: "No such card", id: id, on: connection, close: false)
                return
            }
            var status = cards[seq]?["status"] as? String ?? "pending"
            if status == "pending", let model = data["model"] as? String {
                // Model picker: an expensive model needs confirming first.
                if let warning = cards[seq]?["warn"] as? String, data["confirmed"] as? Bool != true {
                    send(type: "prompt.respond.ack", id: id,
                         data: ["card_id": cardId, "status": "needs_confirmation", "message": warning], on: connection)
                    return
                }
                status = "chosen"
                var chosen: [String: Any] = ["model": model, "provider": data["provider"] as? String ?? ""]
                if let scope = data["scope"] as? String { chosen["scope"] = scope }
                updateCard(seq: seq, ["status": status, "chosen": chosen])
            } else if status == "pending" {
                if let choice = data["choice"] as? String, cards[seq]?["kind"] as? String == "choice" {
                    status = "chosen"
                    let label = ((cards[seq]?["options"] as? [[String: Any]]) ?? [])
                        .first { $0["value"] as? String == choice }?["label"] as? String ?? choice
                    updateCard(seq: seq, ["status": status, "answer": label])
                } else if let choice = data["choice"] as? String {
                    let statuses = cards[seq]?["kind"] as? String == "confirm"
                        ? ["once": "confirmed_once", "always": "confirmed_always", "cancel": "cancelled"]
                        : ["once": "allowed_once", "session": "allowed_session", "always": "allowed_always", "deny": "denied"]
                    status = respondStatusOverride ?? statuses[choice] ?? "denied"
                    var changes: [String: Any] = ["status": status]
                    if let reason = data["reason"] as? String { changes["reason"] = reason }
                    updateCard(seq: seq, changes)
                } else {
                    status = respondStatusOverride ?? "answered"
                    let answer = (data["text"] as? String) ?? ((data["answers"] as? [String]) ?? []).joined(separator: ", ")
                    updateCard(seq: seq, ["status": status, "answer": answer])
                }
            }
            send(type: "prompt.respond.ack", id: id, data: ["card_id": cardId, "status": status], on: connection)

        case "groups.list":
            send(type: "groups.list.result", id: id, data: ["groups": groups], on: connection)
        case "group.create":
            let members = data["members"] as? [String] ?? []
            guard members.count >= 2 else {
                send(error: "INVALID_GROUP", reason: "A group needs at least two agents", id: id, on: connection, close: false)
                return
            }
            let group: [String: Any] = ["group_id": "g\(groups.count + 1)", "name": data["name"] as? String ?? "",
                                        "members": members, "created_at": "2026-11-19T10:00:00Z"]
            groups.append(group)
            send(type: "group.create.result", id: id, data: ["group": group], on: connection)
        case "skills.list":
            send(type: "skills.list.result", id: id, data: ["skills": skillList], profileId: message["profile_id"] as? String, on: connection)
        case "live.engine.get", "live.engine.set":
            let asked = message["type"] as? String ?? "live.engine.get"
            if asked == "live.engine.set" { liveEngine = data["engine"] as? String ?? liveEngine }
            let list: [[String: Any]] = [
                ["id": "agent", "name": "Your agent", "available": true],
                ["id": "gpt-live", "name": "GPT-Live", "available": true],
                ["id": "fish-live", "name": "Fish Live 3", "available": false, "reason": "Needs a Fish Audio API key"]]
            let reply: [String: Any] = ["engine": liveEngine, "engines": list]
            send(type: asked + ".result", id: id, data: reply, profileId: message["profile_id"] as? String, on: connection)
        case "live.start":
            send(type: "live.start.result", id: id, data: ["engine": data["engine"] ?? "", "session_id": "live_1"],
                 profileId: message["profile_id"] as? String, on: connection)
            send(type: "live.audio", data: ["data": Data(repeating: 0, count: 480).base64EncodedString()],
                 profileId: message["profile_id"] as? String, on: connection)
        case "live.audio":
            liveAudioReceived += 1
        case "live.stop":
            send(type: "live.stop.result", id: id, data: ["stopped": true], on: connection)
        case "mcp.all":
            send(type: "mcp.all.result", id: id, data: ["servers": mcpServers], on: connection)
        case "mcp.registry.search":
            send(type: "mcp.registry.search.result", id: id, data: ["results": [
                ["id": "io.github.acme/weather", "name": "weather", "title": "Weather", "description": "Forecasts",
                 "version": "2.0.0", "kind": "url", "needs": [] as [Any], "runnable": true, "vetted": false]]], on: connection)
        case "mcp.add":
            let to = data["to"] as? [String] ?? []
            mcpServers.append(["name": "weather", "description": "Forecasts", "source": "registry", "kind": "url",
                               "url": "https://weather.example/mcp", "auth": "oauth",
                               "agents": to.map { ["profile_id": $0, "enabled": true, "tools": "all", "signed_in": false] }])
            send(type: "mcp.add.result", id: id, data: ["name": "weather", "added": to, "failed": [] as [Any],
                                                        "test": ["ok": false, "failure": "auth_required", "sign_in": true]], on: connection)
        case "mcp.signin.start":
            send(type: "mcp.signin.start.result", id: id, data: ["flow_id": "f1", "status": "authorization_required",
                                                                 "authorization_url": "https://auth.example/authorize?state=s1"], on: connection)
        case "mcp.signin.finish":
            let ok = (data["callback_url"] as? String ?? "").contains("state=s1")
            send(type: "mcp.signin.finish.result", id: id, data: ok ? ["status": "approved", "tools": [["name": "forecast", "description": ""]]]
                 : ["status": "error", "error": "The sign-in didn't match"], on: connection)
        case "skills.all":
            let shared: [[String: Any]] = skillList.map { skill in
                ["name": skill["name"] ?? "", "description": skill["description"] ?? "",
                 "agents": [["profile_id": "default", "source": skill["source"] ?? "local",
                             "enabled": skill["enabled"] ?? true, "essential": skill["essential"] ?? false]]]
            }
            send(type: "skills.all.result", id: id, data: ["skills": shared], on: connection)
        case "skill.copy":
            let name = data["name"] as? String ?? ""
            let to = data["to"] as? [String] ?? []
            send(type: "skill.copy.result", id: id, data: ["name": name, "added": to, "failed": [] as [[String: Any]]], on: connection)
        case "skill.enable":
            let name = data["name"] as? String ?? ""
            guard let index = skillList.firstIndex(where: { $0["name"] as? String == name }) else {
                send(error: "UNKNOWN_SKILL", reason: "That skill isn't there any more", id: id, on: connection, close: false)
                return
            }
            skillList[index]["enabled"] = data["enabled"] as? Bool ?? true
            send(type: "skill.enable.result", id: id, data: ["skill": skillList[index]], on: connection)
        case "skills.search":
            send(type: "skills.search.result", id: id, data: ["results": [["name": "pdf", "identifier": "official/pdf", "source": "official",
                                                                            "trust_level": "builtin", "description": "Read PDFs"]]], on: connection)
        case "skill.scan":
            send(type: "skill.scan.result", id: id, data: ["name": "pdf", "trust_level": "builtin", "verdict": "safe", "policy": "allow",
                                                           "findings": [] as [Any]], on: connection)
        case "skill.install":
            let skill: [String: Any] = ["name": "pdf", "description": "Read PDFs", "source": "hub", "enabled": true, "essential": false]
            skillList.append(skill)
            send(type: "skill.install.result", id: id, data: ["skill": skill], on: connection)
        case "skill.draft":
            send(type: "skill.draft.result", id: id, data: ["name": "weekly-review", "description": "Sum up my week",
                                                            "content": "---\nname: weekly-review\ndescription: Sum up my week\n---\n\nSteps"], on: connection)
        case "analytics.get":
            analyticsAsked.append(data)
            let days = data["days"] as? Int ?? 7
            send(type: "analytics.get.result", id: id, data: [
                "days": days, "since": "2026-11-15",
                "totals": ["cost_usd": 35.94, "tokens": 484_294_564, "sessions": 669],
                "daily": (0..<days).map { ["day": String(format: "2026-11-%02d", 15 + $0), "cost_usd": Double($0), "tokens": 1000 * $0] },
                "by_agent": [["profile_id": "coder", "cost_usd": 29.4, "tokens": 75_392_502, "sessions": 40]],
                "by_model": [["model": "anthropic/claude-sonnet-5.5", "cost_usd": 29.33, "tokens": 70_000_000]],
                "by_source": [["source": "kanban", "cost_usd": 26.89, "tokens": 60_000_000]],
                "estimated": true,
                "accounts": [["provider": "openrouter", "title": "Account limits",
                              "windows": [["label": "API key quota", "used_percent": 17.1, "detail": "$82.87 of $100.00 remaining"]],
                              "details": ["Credits balance: $8.81"], "agents": ["coder"]]]], on: connection)
        case "group.details":
            send(type: "group.details.result", id: id, data: [
                "group": groups.first ?? [:],
                "members": [["profile_id": "coder", "model": "openrouter/fast-model", "title": "Launch plan",
                             "usage": ["input_tokens": 12000, "output_tokens": 2100, "context_tokens": 6000,
                                       "context_length": 200000, "cost_usd": 0.12]],
                            ["profile_id": "writer", "usage": [:]]],
                "totals": ["cost_usd": 0.12, "input_tokens": 12000, "output_tokens": 2100]], on: connection)
        case "group.start":
            let members = [data["from"] as? String ?? ""] + (data["members"] as? [String] ?? [])
            if let existing = groups.first(where: { Set($0["members"] as? [String] ?? []) == Set(members) }) {
                send(type: "group.start.result", id: id, data: ["group": existing, "created": false], on: connection)
                return
            }
            let group: [String: Any] = ["group_id": "g\(groups.count + 1)", "name": "Started", "members": members]
            groups.append(group)
            send(type: "group.start.result", id: id, data: ["group": group, "created": true], on: connection)
        case "group.update":
            let gid = data["group_id"] as? String ?? ""
            guard let index = groups.firstIndex(where: { $0["group_id"] as? String == gid }) else {
                send(error: "UNKNOWN_GROUP", reason: "That group doesn't exist any more", id: id, on: connection, close: false)
                return
            }
            if let name = data["name"] as? String { groups[index]["name"] = name }
            if let members = data["members"] as? [String] { groups[index]["members"] = members }
            send(type: "group.update.result", id: id, data: ["group": groups[index]], on: connection)
        case "group.delete":
            let gid = data["group_id"] as? String ?? ""
            groups.removeAll { $0["group_id"] as? String == gid }
            send(type: "group.delete.result", id: id, data: ["group_id": gid], on: connection)

        case "delegation.stop":
            // Helpers (docs/delegation.md): every working helper on the card, or just the one asked.
            let seq = data["seq"] as? Int ?? -1
            guard helpersStoppable.keys.contains(seq) else {
                send(error: "UNKNOWN_CARD", reason: "Those helpers have already finished", id: id, on: connection, close: false)
                return
            }
            let wanted = data["helper_id"] as? String
            let stopped = (helpersStoppable[seq] ?? []).filter { wanted == nil || $0 == wanted }
            send(type: "delegation.stop.result", id: id, data: ["stopped": stopped],
                 profileId: message["profile_id"] as? String, on: connection)

        case "chat.read":
            let profile = message["profile_id"] as? String ?? ""
            if let seq = data["seq"] as? Int, seq > readMarkers[profile] ?? 0 { readMarkers[profile] = seq }

        case "device.unpair":
            guard data["device_token"] as? String == acceptedDeviceToken, !unpaired else {
                send(error: "AUTH_FAILED", reason: "Invalid or revoked device token", id: id, on: connection, close: true)
                return
            }
            unpaired = true
            send(type: "device.unpair.ack", id: id,
                 data: ["status": "ok", "device_id": data["device_id"] as? String ?? ""], on: connection)
            queue.asyncAfter(deadline: .now() + 0.1) { connection.cancel() }

        case "profile.create":
            if ignoreCreates { return }
            let name = data["name"] as? String ?? ""
            let profileId = ProfileNaming.id(for: name)
            guard !profileId.isEmpty else {
                send(error: "INVALID_NAME", reason: "Give the agent a name", id: id, on: connection, close: false)
                return
            }
            guard !profiles.contains(where: { $0["profile_id"] == profileId }) else {
                send(error: "PROFILE_EXISTS", reason: "An agent called '\(profileId)' already exists", id: id, on: connection, close: false)
                return
            }
            var created = ["profile_id": profileId, "name": profileId.capitalized, "avatar": "sparkles"]
            if let description = data["description"] as? String { created["description"] = description }
            profiles.append(created)
            send(type: "profile.create.ack", id: id, data: ["status": "ok", "profile": created], on: connection)
            broadcastProfiles()

        case "profile.delete":
            let profileId = data["profile_id"] as? String ?? ""
            if profileId == "default" {
                send(error: "CANNOT_DELETE_DEFAULT", reason: "The default agent can't be deleted", id: id, on: connection, close: false)
            } else if data["confirm"] as? String != profileId {
                send(error: "CONFIRMATION_REQUIRED", reason: "Deleting an agent needs explicit confirmation", id: id, on: connection, close: false)
            } else if !profiles.contains(where: { $0["profile_id"] == profileId }) {
                send(error: "UNKNOWN_PROFILE", reason: "There is no agent called '\(profileId)'", id: id, on: connection, close: false)
            } else if failNextDelete {
                failNextDelete = false
                send(error: "BACKUP_FAILED", reason: "Backup failed, so nothing was deleted", id: id, on: connection, close: false)
            } else {
                profiles.removeAll { $0["profile_id"] == profileId }
                history.removeAll { $0.profile == profileId }
                send(type: "profile.delete.ack", id: id,
                     data: ["status": "ok", "profile_id": profileId, "backup": "lekora-backups/profiles/\(profileId)-x.tar.gz"],
                     on: connection)
                broadcastProfiles()
            }

        case "file.upload.begin":
            let size = data["size"] as? Int ?? 0
            guard size <= 100 * 1024 * 1024 else {
                send(error: "FILE_TOO_LARGE", reason: "Files can be up to 100 MB", id: id, on: connection, close: false)
                return
            }
            let fileId = "f_\(storedFiles.count + 1)"
            let name = data["name"] as? String ?? "file"
            let mime = data["mime"] as? String ?? "application/octet-stream"
            let kind = ["image", "video", "audio"].first { mime.hasPrefix($0 + "/") } ?? "document"
            storedFiles[fileId] = (["file_id": fileId, "name": name, "mime": mime, "size": size, "kind": kind], Data())
            send(type: "file.upload.begin.result", id: id, data: ["file_id": fileId, "chunk_size": fileChunk], on: connection)

        case "file.upload.chunk":
            let fileId = data["file_id"] as? String ?? ""
            if failUploads {
                send(error: "UNAVAILABLE", reason: "Disk full", id: id, on: connection, close: false)
                return
            }
            guard var stored = storedFiles[fileId], let piece = Data(base64Encoded: data["data"] as? String ?? "") else {
                send(error: "UNKNOWN_FILE", reason: "That upload isn't here", id: id, on: connection, close: false)
                return
            }
            stored.data.append(piece)
            storedFiles[fileId] = stored
            send(type: "file.upload.chunk.result", id: id, data: ["file_id": fileId, "received": stored.data.count], on: connection)

        case "file.upload.end":
            let fileId = data["file_id"] as? String ?? ""
            guard let stored = storedFiles[fileId] else { return }
            send(type: "file.upload.end.result", id: id, data: ["file": stored.meta], on: connection)

        case "file.read":
            let fileId = data["file_id"] as? String ?? ""
            let offset = data["offset"] as? Int ?? 0
            guard let stored = storedFiles[fileId] else {
                send(error: "UNKNOWN_FILE", reason: "That file isn't here", id: id, on: connection, close: false)
                return
            }
            let end = min(offset + fileChunk, stored.data.count)
            let piece = stored.data.subdata(in: offset..<end)
            send(type: "file.read.result", id: id, data: [
                "file_id": fileId, "offset": offset, "data": piece.base64EncodedString(),
                "size": stored.data.count, "done": end >= stored.data.count], on: connection)

        case "files.usage":
            send(type: "files.usage.result", id: id, data: [
                "bytes": storedFiles.values.reduce(0) { $0 + $1.data.count }, "count": storedFiles.count], on: connection)

        case "agent.tools.get":
            send(type: "agent.tools.get.result", id: id, data: toolsData(),
                 profileId: message["profile_id"] as? String, on: connection)

        case "agent.tools.set":
            for (key, on) in data["changes"] as? [String: Bool] ?? [:] {
                if on { enabledTools.insert(key) } else { enabledTools.remove(key) }
            }
            send(type: "agent.tools.set.result", id: id, data: toolsData(),
                 profileId: message["profile_id"] as? String, on: connection)

        case "voice.settings.get":
            send(type: "voice.settings.get.result", id: id,
                 data: ["settings": voiceSettings, "hermes_voice": ["available": hermesVoiceAvailable, "provider": "elevenlabs"]],
                 profileId: message["profile_id"] as? String, on: connection)

        case "status_updates.set":
            let chat = message["profile_id"] as? String ?? ""
            let value = data["value"] as? String ?? ""
            guard ["minimal", "all"].contains(value) else {
                send(error: "INVALID_SETTING", reason: "Status updates are Minimal or All", id: id, on: connection, close: false)
                return
            }
            statusUpdateChanges.append((chat, value))
            statusUpdates = (statusUpdates ?? [:]).merging([chat: value]) { $1 }
            send(type: "status_updates.set.result", id: id, data: ["value": value], profileId: chat, on: connection)

        case "voice.settings.set":
            voiceSettings = data["settings"] as? [String: Any] ?? voiceSettings
            send(type: "voice.settings.set.result", id: id, data: ["settings": voiceSettings],
                 profileId: message["profile_id"] as? String, on: connection)

        case "chats.list":
            send(type: "chats.list.result", id: id, data: chatsPage(data),
                 profileId: message["profile_id"] as? String, on: connection)

        case "chat.delete":
            let sid = data["session_id"] as? String ?? ""
            let profile = message["profile_id"] as? String
            if let words = activeSessions[sid] {
                send(error: "CHAT_ACTIVE", reason: words, id: id, on: connection, close: false)
                return
            }
            guard chats.contains(where: { $0["session_id"] as? String == sid })
                    || everyChat.contains(where: { $0["session_id"] as? String == sid }) else {
                send(error: "UNKNOWN_CHAT", reason: "That chat isn't one of this agent's", id: id, on: connection, close: false)
                return
            }
            deletedSessions.append((profile, sid))
            chats.removeAll { $0["session_id"] as? String == sid }
            everyChat.removeAll { $0["session_id"] as? String == sid }
            overview = overview.map { agent in
                var agent = agent
                let all = ([agent["latest"]].compactMap { $0 as? [String: Any] } + (agent["recent"] as? [[String: Any]] ?? []))
                    .filter { $0["session_id"] as? String != sid }
                agent["latest"] = all.first ?? NSNull()
                agent["recent"] = Array(all.dropFirst())
                return agent
            }
            if sid == currentChat { currentChat = "s_fresh" }  // Hermes' /new first
            send(type: "chat.delete.result", id: id, data: ["session_id": sid], profileId: profile, on: connection)

        case "chat.rename":
            // As the plugin does: Hermes' own title rules, then every phone told (this one too).
            let sid = data["session_id"] as? String ?? ""
            let profile = message["profile_id"] as? String
            let title = (data["title"] as? String ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if title.isEmpty {
                send(error: "INVALID_TITLE", reason: "Give the chat a name.", id: id, on: connection, close: false)
                return
            }
            if let words = refusedTitles[title] {
                send(error: "INVALID_TITLE", reason: words, id: id, on: connection, close: false)
                return
            }
            guard chats.contains(where: { $0["session_id"] as? String == sid })
                    || everyChat.contains(where: { $0["session_id"] as? String == sid }) else {
                send(error: "UNKNOWN_CHAT", reason: "That chat isn't one of this agent's", id: id, on: connection, close: false)
                return
            }
            func retitled(_ chat: [String: Any]) -> [String: Any] {
                guard chat["session_id"] as? String == sid else { return chat }
                var chat = chat
                chat["title"] = title
                return chat
            }
            chats = chats.map(retitled)
            everyChat = everyChat.map(retitled)
            overview = overview.map { agent in
                var agent = agent
                if let latest = agent["latest"] as? [String: Any] { agent["latest"] = retitled(latest) }
                agent["recent"] = (agent["recent"] as? [[String: Any]] ?? []).map(retitled)
                return agent
            }
            send(type: "chat.rename.result", id: id, data: ["session_id": sid, "title": title], profileId: profile, on: connection)
            send(type: "chat.renamed", data: ["session_id": sid, "title": title], profileId: profile, on: connection)

        case "chats.overview":
            send(type: "chats.overview.result", id: id, data: ["agents": overview], on: connection)

        case "chats.search":
            let query = (data["query"] as? String ?? "").lowercased()
            let results: [[String: Any]] = everyChat.compactMap { chat in
                let words = [chat["title"], chat["preview"]].compactMap { $0 as? String }
                guard let hit = words.first(where: { $0.lowercased().contains(query) }) else { return nil }
                var chat = chat
                chat["match"] = hit
                return chat
            }
            send(type: "chats.search.result", id: id, data: ["results": results], on: connection)

        case "continuity.allow":
            continuityAllowed = true
            send(type: "continuity.allow.result", id: id,
                 data: ["allowed": true, "changed": "Added lekora-owner to Hermes' admin list in Default's settings. Backup: lekora-backups/config/default/config-1.yaml"],
                 on: connection)

        case "chat.history":
            let sid = data["session_id"] as? String ?? ""
            send(type: "chat.history.result", id: id, data: ["session_id": sid, "messages": chatHistory[sid] ?? []],
                 profileId: message["profile_id"] as? String, on: connection)

        case "chat.resume":
            let sid = data["session_id"] as? String ?? ""
            if let words = refusedSessions[sid] {
                send(error: "RESUME_REFUSED", reason: words, id: id, on: connection, close: false)
                return
            }
            if otherAppSessions.contains(sid), continuityAllowed != true {
                send(error: "NEEDS_PERMISSION", reason: "This chat started in another app.", id: id, on: connection, close: false)
                return
            }
            currentChat = data["session_id"] as? String ?? currentChat
            send(type: "chat.resume.result", id: id, data: ["session_id": currentChat],
                 profileId: message["profile_id"] as? String, on: connection)

        case "schedules.list":
            let profile = message["profile_id"] as? String
            send(type: "schedules.list.result", id: id,
                 data: ["jobs": scheduleJobs.filter { profile == nil || $0["profile_id"] as? String == profile }], on: connection)
        case "schedule.preview":
            let text = data["schedule"] as? String ?? ""
            guard text != "whenever" else {
                send(error: "INVALID_SCHEDULE", reason: "Invalid schedule 'whenever'. Use: 'every 30m', 'weekdays at 9am'",
                     id: id, on: connection, close: false)
                return
            }
            send(type: "schedule.preview.result", id: id, data: [
                "kind": "cron", "display": text, "expr": text,
                "next": ["2026-11-18T09:00:00-06:00", "2026-11-19T09:00:00-06:00"]], on: connection)
        case "schedule.draft":
            send(type: "schedule.draft.result", id: id, data: [
                "name": "Morning inbox", "prompt": "Summarise my unread email and say what needs a reply.",
                "schedule": "0 8 * * 1-5",
                "preview": ["kind": "cron", "display": "0 8 * * 1-5", "expr": "0 8 * * 1-5",
                            "next": ["2026-11-18T08:00:00-06:00"]]], profileId: message["profile_id"] as? String, on: connection)
        case "schedule.create":
            let profile = message["profile_id"] as? String ?? ""
            let job = scheduleJob(data, id: "j\(scheduleJobs.count + 1)", profile: profile)
            scheduleJobs.append(job)
            send(type: "schedule.create.result", id: id, data: ["job": job], profileId: profile, on: connection)
        case "schedule.update", "schedule.pause", "schedule.resume", "schedule.run", "schedule.delete",
             "schedule.runs", "schedule.output":
            let type = message["type"] as? String ?? ""
            let profile = message["profile_id"] as? String ?? ""
            guard let jobId = data["job_id"] as? String,
                  let index = scheduleJobs.firstIndex(where: { $0["id"] as? String == jobId }) else {
                send(error: "UNKNOWN_SCHEDULE", reason: "That schedule isn't on this agent any more", id: id, on: connection, close: false)
                return
            }
            switch type {
            case "schedule.update":
                var job = scheduleJobs[index]
                let changes = data["changes"] as? [String: Any] ?? [:]
                for key in ["name", "prompt", "model", "skills"] where changes.keys.contains(key) { job[key] = changes[key] }
                if let text = changes["schedule"] as? String { job = scheduleJob(job.merging(["schedule": text]) { $1 }, id: jobId, profile: profile) }
                if changes.keys.contains("repeat") { job["repeat"] = ["times": changes["repeat"] ?? NSNull(), "completed": 0] }
                job["last_changes"] = changes
                scheduleJobs[index] = job
            case "schedule.pause": scheduleJobs[index]["state"] = "paused"; scheduleJobs[index]["enabled"] = false
            case "schedule.resume": scheduleJobs[index]["state"] = "scheduled"; scheduleJobs[index]["enabled"] = true
            case "schedule.run":
                guard scheduleJobs[index]["state"] as? String != "paused" else {
                    send(error: "SCHEDULE_REFUSED", reason: "It's paused. Resume it first, then run it", id: id, on: connection, close: false)
                    return
                }
                scheduleJobs[index]["next_run_at"] = "2026-11-17T19:30:00-06:00"
            case "schedule.delete":
                scheduleJobs.remove(at: index)
                send(type: type + ".result", id: id, data: ["job_id": jobId], profileId: profile, on: connection)
                return
            case "schedule.runs":
                send(type: type + ".result", id: id, data: ["runs": [
                    ["id": "r2", "started_at": 1_794_916_849.0, "ended_at": 1_794_916_861.0, "status": "ok", "title": "Morning"],
                    ["id": "r1", "started_at": 1_794_830_449.0, "status": "failed", "title": "Morning"]]], profileId: profile, on: connection)
                return
            default:
                send(type: type + ".result", id: id, data: ["text": "Three new emails."], profileId: profile, on: connection)
                return
            }
            send(type: type + ".result", id: id, data: ["job": scheduleJobs[index]], profileId: profile, on: connection)
        case "kanban.board":
            let archived = data["archived"] as? Bool ?? false
            let tasks = kanbanTasks.compactMap { $0["id"] as? String }.compactMap(kanbanCard)
                .filter { archived || $0["status"] as? String != "archived" }
            let columns = ["triage", "todo", "ready", "running", "blocked", "review", "done"].map { ["key": $0, "label": $0.capitalized] }
            send(type: "kanban.board.result", id: id, data: [
                "board": "default", "boards": [["slug": "default", "name": "Default", "current": true]],
                "columns": columns, "moves": kanbanMoves, "tasks": tasks], on: connection)
        case "kanban.task":
            guard let taskId = data["task_id"] as? String, let card = kanbanCard(taskId) else {
                send(error: "UNKNOWN_TASK", reason: "That task isn't on this board any more", id: id, on: connection, close: false)
                return
            }
            send(type: "kanban.task.result", id: id, data: [
                "board": "default", "task": card, "comments": kanbanComments[taskId] ?? [],
                "runs": [["id": 1, "profile": "default", "status": "done", "outcome": "completed", "started_at": 1_794_700_000.0,
                          "ended_at": 1_794_700_600.0, "summary": "Did the thing"]],
                "parents": [], "children": [],
                "events": [["id": 1, "kind": "created", "created_at": 1_794_700_000.0, "summary": "Created"]]], on: connection)
        case "kanban.create", "kanban.edit", "kanban.move", "kanban.assign", "kanban.comment", "kanban.link", "kanban.stop":
            let type = message["type"] as? String ?? ""
            var card: [String: Any]?
            if type == "kanban.create" {
                let newId = "t_\(kanbanTasks.count + 1)"
                kanbanTasks.append(["id": newId, "title": data["title"] ?? "", "status": (data["triage"] as? Bool ?? false) ? "triage" : "todo",
                                    "assignee": data["assignee"] ?? NSNull(), "priority": data["priority"] ?? 0,
                                    "created_at": 1_794_800_000.0 + Double(kanbanTasks.count), "body": data["body"] ?? NSNull()])
                card = kanbanCard(newId)
            } else if let taskId = data["task_id"] as? String {
                switch type {
                case "kanban.move":
                    let status = data["status"] as? String ?? ""
                    let from = kanbanTasks.first { $0["id"] as? String == taskId }?["status"] as? String ?? ""
                    guard kanbanMoves[from]?.contains(status) == true else {
                        send(error: "MOVE_REFUSED", reason: "It waits on tasks that aren't done", id: id, on: connection, close: false)
                        return
                    }
                    card = updateKanban(taskId) { $0["status"] = status; $0["note"] = data["note"] ?? NSNull() }
                case "kanban.edit":
                    card = updateKanban(taskId) { $0["title"] = data["title"]; $0["body"] = data["body"]; $0["priority"] = data["priority"] }
                case "kanban.assign":
                    card = updateKanban(taskId) { $0["assignee"] = data["assignee"] ?? NSNull() }
                case "kanban.comment":
                    kanbanComments[taskId, default: []].append(["id": (kanbanComments[taskId]?.count ?? 0) + 1, "author": "Phillip",
                                                                 "body": data["body"] ?? "", "created_at": 1_794_800_000.0])
                    card = kanbanCard(taskId)
                case "kanban.stop":
                    card = updateKanban(taskId) { $0["status"] = "blocked" }
                default:
                    card = updateKanban(taskId) { $0["waits_on"] = (data["remove"] as? Bool ?? false) ? 0 : 1 }
                }
            }
            guard let card else {
                send(error: "UNKNOWN_TASK", reason: "That task isn't on this board any more", id: id, on: connection, close: false)
                return
            }
            send(type: type + ".result", id: id, data: ["board": "default", "task": card], on: connection)
        case "artifacts.list":
            send(type: "artifacts.list.result", id: id, data: ["artifacts": artifacts.map(artifactCard)],
                 profileId: message["profile_id"] as? String, on: connection)

        case "artifact.get":
            guard let found = artifacts.first(where: { $0["artifact_id"] as? String == data["artifact_id"] as? String }) else {
                send(error: "UNKNOWN_ARTIFACT", reason: "There's no artifact with that id in this chat.", id: id, on: connection, close: false)
                return
            }
            let versions = found["versions"] as? [String] ?? []
            let shown = data["version"] as? Int ?? versions.count
            send(type: "artifact.get.result", id: id, data: artifactCard(found).merging([
                "shown_version": shown, "content": versions[shown - 1],
                "versions": versions.indices.reversed().map { ["version": $0 + 1, "author": $0 == 0 ? "agent" : "user"] },
            ].merging(found["page_state"].map { ["page_state": $0] } ?? [:]) { $1 }) { $1 },
                 profileId: message["profile_id"] as? String, on: connection)
        case "artifact.state.save":
            guard let index = artifacts.firstIndex(where: { $0["artifact_id"] as? String == data["artifact_id"] as? String }) else { return }
            artifacts[index]["page_state"] = data["state"]
            send(type: "artifact.state.save.result", id: id, data: ["artifact_id": data["artifact_id"] ?? "", "saved": true],
                 profileId: message["profile_id"] as? String, on: connection)

        case "artifact.save":
            guard let index = artifacts.firstIndex(where: { $0["artifact_id"] as? String == data["artifact_id"] as? String }) else { return }
            var versions = artifacts[index]["versions"] as? [String] ?? []
            guard data["base_version"] as? Int == versions.count else {
                send(error: "ARTIFACT_CHANGED", reason: "It was changed meanwhile.", id: id, on: connection, close: false)
                return
            }
            versions.append(data["content"] as? String ?? "")
            artifacts[index]["versions"] = versions
            send(type: "artifact.save.result", id: id, data: ["artifact": artifactCard(artifacts[index])],
                 profileId: message["profile_id"] as? String, on: connection)

        case "voice.direct.get", "voice.direct.set":
            if message["type"] as? String == "voice.direct.set" {
                directVoice = data["settings"] as? [String: Any] ?? directVoice
                if let key = data["key"] as? [String: Any], let provider = key["provider"] as? String {
                    directKeys[provider] = (key["value"] as? String ?? "").isEmpty ? "" : "app"
                }
            }
            send(type: (message["type"] as? String ?? "") + ".result", id: id,
                 data: ["settings": directVoice, "keys": directKeys, "hermes_streaming": NSNull()],
                 profileId: message["profile_id"] as? String, on: connection)

        case "voice.direct.test":
            let meta = storeFile(Data("RIFF sample".utf8), name: "Voice sample.wav", mime: "audio/wav")
            send(type: "voice.direct.test.result", id: id, data: ["file": meta],
                 profileId: message["profile_id"] as? String, on: connection)

        case "voice.speak":
            let seq = data["seq"] as? Int ?? 0
            let meta = storeFile(Data("ID3 speech \(seq)".utf8), name: "Reply \(seq).mp3", mime: "audio/mpeg")
            send(type: "voice.speak.result", id: id, data: ["seq": seq, "file": meta, "files": [meta]],
                 profileId: message["profile_id"] as? String, on: connection)

        case "chat.send":
            // Like the plugin: unknown agents are rejected; replies come from the agent addressed.
            let profile = message["profile_id"] as? String ?? ""
            guard profiles.contains(where: { $0["profile_id"] == profile }) else {
                send(error: "UNKNOWN_PROFILE", reason: "Unknown profile", id: id, on: connection, close: false)
                return
            }
            let text = data["text"] as? String ?? ""
            let reply = "\(profile) says: \(text)"
            let seq = (history.last?.seq ?? 0) + 1
            history.append((seq, "user", text, profile))
            history.append((seq + 1, "assistant", reply, profile))
            // Like the plugin: the sender gets its own message back with its seq and client_id.
            var echo = messageData(history[history.count - 2])
            if let id { echo["client_id"] = id }
            if let ids = data["files"] as? [String] {
                echo["files"] = ids.compactMap { storedFiles[$0]?.meta }
                sentFiles.append(ids)
            }
            if let voice = data["voice"] as? [String: Any] {
                echo["voice"] = voice
                messageVoice[history[history.count - 2].seq] = voice
                sentVoice.append(voice)
            }
            send(type: "chat.message", data: echo, profileId: profile, on: connection)
            send(type: "chat.message", data: messageData(history[history.count - 1]),
                 profileId: profile, on: connection)

        default:
            break
        }
    }

    private func send(type: String, id: String? = nil, data: [String: Any], profileId: String? = nil, on connection: NWConnection) {
        var envelope: [String: Any] = [
            "v": 1, "id": id ?? UUID().uuidString, "type": type,
            "instance_id": pretendInstanceId ?? instanceId, "ts": "2026-11-07T21:05:00Z", "data": data,
        ]
        if let profileId { envelope["profile_id"] = profileId }
        guard let body = try? JSONSerialization.data(withJSONObject: envelope) else { return }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "message", metadata: [metadata])
        connection.send(content: body, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }

    private func send(error code: String, reason: String, id: String?, on connection: NWConnection, close: Bool) {
        send(type: "error", id: id, data: ["code": code, "reason": reason, "recoverable": false], on: connection)
        if close {
            queue.asyncAfter(deadline: .now() + 0.1) { connection.cancel() }
        }
    }
}

private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

/// Keychain stand-in for tests.
final class InMemoryCredentialStore: CredentialStore {
    private(set) var values: [String: String] = [:]

    func save(key: String, value: String) throws { values[key] = value }
    func get(key: String) throws -> String? { values[key] }
    func delete(key: String) throws { values[key] = nil }
}

@MainActor
func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}
