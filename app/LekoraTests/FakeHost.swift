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
    /// The conversation every message is in (`currentChat`, to see them in the chat); nil = not said.
    var messageSession: String?

    /// Several chats per agent (docs/multiple-chats.md, protocol.md §37). A message's `profile` above is its
    /// chat's key; false acts like a plugin from before (one chat per agent, never a `chat_id`).
    var multiChat = false
    /// More facts about a chat in `hello.ack.chats`, by key (title, working, needs_you, session_id).
    var liveChatFacts: [String: [String: Any]] = [:]
    /// The project each new chat asked for, by key.
    var chatProjects: [String: String] = [:]
    /// The chat `chat.open` puts a conversation in.
    var opensChat = "default.c-0123456789abcdef"

    private func liveChat(_ key: String) -> [String: Any] {
        let chat = ChatKey(key)
        var data: [String: Any] = ["profile_id": chat.profileId, "read": readMarkers[key] ?? 0,
                                   "last_at": Double(history.last { $0.profile == key }?.seq ?? 0)]
        if let chatId = chat.chatId { data["chat_id"] = chatId }
        return data.merging(liveChatFacts[key] ?? [:]) { _, fact in fact }
    }

    /// The chat a request is about.
    private func chatKey(of message: [String: Any]) -> String {
        message["chat_id"] as? String ?? message["profile_id"] as? String ?? ""
    }

    /// The routing saved by models.routing.set (docs/model-picker.md).
    var routing: [String: Any] = ["mode": "balanced", "hosts": []]
    /// Backup models (docs/backup-models.md): each agent's saved entries, and every agent's main model.
    var backupLists: [String: [[String: String]]] = [:]
    var backupMain: [String: String]? = ["provider": "aimlapi", "model": "maker/main-model"]
    /// Agents a `set` with `all` can't write.
    var backupsFail: [String] = []
    /// The next `set` is refused with this code.
    var backupsRefusal: String?
    /// A plugin from before backup models.
    var lacksBackups = false
    private var backupRefs = 0

    /// Saved entries for one agent, each with its own ref.
    func saveBackups(_ models: [(provider: String, model: String)], for profile: String) {
        backupLists[profile] = models.map { newBackup($0.provider, $0.model) }
    }

    private func newBackup(_ provider: String, _ model: String) -> [String: String] {
        backupRefs += 1
        return ["ref": "r\(backupRefs)", "provider": provider, "model": model]
    }

    private func backupsData(_ profile: String) -> [String: Any] {
        let list = backupLists[profile] ?? []
        func plain(_ entries: [[String: String]]) -> [String] { entries.map { "\($0["provider"] ?? "") \($0["model"] ?? "")" } }
        let ids = profiles.compactMap { $0["profile_id"] }
        return ["main": backupMain as Any? ?? NSNull(), "backups": list,
                "same_for_all": ids.allSatisfy { plain(backupLists[$0] ?? []) == plain(list) }, "agents": ids.count]
    }

    private func answerBackups(_ type: String, _ data: [String: Any], profile: String, id: String?, on connection: NWConnection) {
        if lacksBackups {
            send(error: "INVALID_MESSAGE", reason: "Unknown message type: \(type)", id: id, on: connection, close: false)
            return
        }
        var failed: [String] = []
        if type == "models.backups.set" {
            if let code = backupsRefusal {
                backupsRefusal = nil
                send(error: code, reason: code == "CHANGED" ? "The list changed." : "Hermes couldn't save it.", id: id, on: connection, close: false)
                return
            }
            let all = data["all"] as? Bool ?? false
            var list: [[String: String]] = []
            for entry in data["backups"] as? [[String: String]] ?? [] {
                if let ref = entry["ref"] {
                    guard let kept = backupLists[profile]?.first(where: { $0["ref"] == ref }) else {
                        send(error: "CHANGED", reason: "The list changed.", id: id, on: connection, close: false)
                        return
                    }
                    list.append(kept)
                } else {
                    list.append(newBackup(entry["provider"] ?? "", entry["model"] ?? ""))
                }
            }
            for agent in all ? profiles.compactMap({ $0["profile_id"] }) : [profile] {
                if all && backupsFail.contains(agent) { failed.append(agent) } else { backupLists[agent] = list }
            }
        }
        var reply = backupsData(profile)
        if type == "models.backups.set" { reply["failed"] = failed }
        send(type: type + ".result", id: id, data: reply, profileId: profile, on: connection)
    }

    /// Restarting Hermes (docs/restart.md). `restartBoot`: this run of it; nil: it can't be restarted from the app.
    var restartBoot: String?
    var restartPending = false
    var restartBusy = 0
    var restartBackground = 0
    /// The error `hermes.restart` answers with.
    var restartRefusal: String?

    /// Setup (docs/setup-wizard.md, protocol.md §38). `hasSetup`: `hello.ack` says `setup: true`.
    var hasSetup = false
    var setupAgents: [[String: String]] = []
    var setupExtras: [[String: Any]] = []
    var setupProviders: [[String: Any]] = []
    var setupModels: [[String: Any]] = [["id": "maker/one", "name": "One", "recommended": false],
                                        ["id": "maker/two", "name": "Two", "recommended": true]]
    /// Refuses the next setup request of this type with (code, reason).
    var setupRefusals: [String: (code: String, reason: String)] = [:]
    var setupKeyAnswer: [String: Any] = ["checked": true, "failed": [String](), "restart": [String]()]
    var setupSignInPage = "https://example.com/device"
    /// What `setup.sign_in.status` says, one after another; the last one stays.
    var setupSignInStates = ["waiting"]
    /// Agents `setup.choose` can't save for, with the reason.
    var setupChooseFails: [[String: String]] = []
    /// What `setup.test` answers, one after another; the last one stays.
    var setupTests: [[String: Any]] = [["ok": true, "seconds": 2.1]]

    private func answerSetup(_ type: String, _ data: [String: Any], id: String?, on connection: NWConnection) {
        if let refusal = setupRefusals.removeValue(forKey: type) {
            send(error: refusal.code, reason: refusal.reason, id: id, on: connection, close: false)
            return
        }
        var reply: [String: Any] = [:]
        switch type {
        case "setup.status": reply = ["hermes": "1.1.0", "plugin": "1.4.0", "agents": setupAgents, "extras": setupExtras]
        case "setup.providers": reply = ["providers": setupProviders]
        case "setup.key": reply = setupKeyAnswer
        case "setup.sign_in.start": reply = ["session": "s1", "code": "ABCD-1234", "url": setupSignInPage, "expires_in": 900]
        case "setup.sign_in.status":
            reply = ["state": setupSignInStates.count > 1 ? setupSignInStates.removeFirst() : setupSignInStates[0]]
        case "setup.address": reply = ["address": "http://localhost:11434/v1", "models": setupModels]
        case "setup.models": reply = ["models": setupModels]
        case "setup.choose":
            let chosen = Set(data["agents"] as? [String] ?? []).subtracting(setupChooseFails.compactMap { $0["profile_id"] })
            for index in setupAgents.indices where chosen.contains(setupAgents[index]["profile_id"] ?? "") {
                setupAgents[index]["state"] = "ready"
                setupAgents[index]["provider"] = data["provider"] as? String
                setupAgents[index]["provider_name"] = "Maker"
                setupAgents[index]["model"] = data["model"] as? String
            }
            reply = ["agents": setupAgents.filter { chosen.contains($0["profile_id"] ?? "") }, "failed": setupChooseFails]
        case "setup.test": reply = setupTests.count > 1 ? setupTests.removeFirst() : setupTests[0]
        default: break
        }
        send(type: type + ".result", id: id, data: reply, on: connection)
    }

    /// Keys (docs/keys.md, protocol.md §34). `hasKeys`: `hello.ack` says `keys: true`.
    var hasKeys = false
    /// The names Hermes lists, set or not.
    struct KeyListed {
        var name: String
        var label: String
        var group = "tools"
        var url: String? = nil
        var oneAgent = false
    }
    var keysListed: [KeyListed] = []
    /// What each agent's `.env` holds: name → agent → value.
    var keysSaved: [String: [String: String]] = [:]
    var keysUnreadable: [String] = []
    /// Refuses the next keys request with this (code, reason).
    var keysRefusal: (code: String, reason: String)?
    /// Agents a change can't write, and those that need a restart after one.
    var keysFail: [String] = []
    var keysRestart: [String] = []
    /// What the computer makes of a name, by the name asked: (name, title, matched service's name and label).
    /// One that isn't here is answered as it was typed. `keysCheckDelay` holds that name's answer back.
    var keysChecks: [String: (name: String, title: String, match: (name: String, label: String)?)] = [:]
    var keysCheckDelay: [String: Double] = [:]
    /// What each key of your own was called, and where it was put.
    var keysLabels: [String: String] = [:]
    var keysOwnGroups: [String: String] = [:]
    /// The category the computer suggests, by the name asked. None: a plugin from before categories.
    var keysGroups: [String: String] = [:]

    /// A key as the plugin describes it: never its value.
    private func keyEntry(_ name: String) -> [String: Any] {
        let listed = keysListed.first { $0.name == name }
            ?? KeyListed(name: name, label: keysLabels[name] ?? name, group: keysOwnGroups[name] ?? "own")
        let saved = keysSaved[name] ?? [:]
        let agents = profiles.compactMap { $0["profile_id"] }.filter { !keysUnreadable.contains($0) }
        let entries: [[String: Any]] = agents.compactMap { agent in
            guard let value = saved[agent] else { return nil }
            var entry: [String: Any] = ["profile_id": agent]
            if value.count >= 12 { entry["last4"] = String(value.suffix(4)) }
            return entry
        }
        var key: [String: Any] = ["name": name, "label": listed.label, "group": listed.group, "one_agent": listed.oneAgent,
                                  "same": Set(saved.values).count <= 1, "agents": entries]
        if let url = listed.url { key["url"] = url }
        if !keysListed.contains(where: { $0.name == name }) { key["own"] = true }
        return key
    }

    private func answerKeys(_ type: String, _ data: [String: Any], id: String?, on connection: NWConnection) {
        if let refusal = keysRefusal {
            keysRefusal = nil
            send(error: refusal.code, reason: refusal.reason, id: id, on: connection, close: false)
            return
        }
        let name = data["name"] as? String ?? ""
        let asked = data["agents"] as? [String] ?? []
        var done: [String] = []
        var failed: [[String: String]] = []
        switch type {
        case "keys.check":
            let label = data["label"] as? String ?? ""
            let answer = keysChecks[label]
            var reply: [String: Any] = ["label": label, "name": answer?.name ?? KeysText.derivedName(label),
                                        "title": answer?.title ?? label]
            if let match = answer?.match { reply["match"] = ["name": match.name, "label": match.label] }
            if let group = keysGroups[label] { reply["group"] = group }
            queue.asyncAfter(deadline: .now() + (keysCheckDelay[label] ?? 0)) { [weak self] in
                self?.send(type: "keys.check.result", id: id, data: reply, on: connection)
            }
            return
        case "keys.list":
            let own = keysSaved.keys.filter { name in !keysListed.contains { $0.name == name } }.sorted()
            send(type: "keys.list.result", id: id,
                 data: ["keys": (keysListed.map(\.name) + own).map(keyEntry), "unreadable": keysUnreadable], on: connection)
            return
        case "keys.set", "keys.remove", "keys.share":
            let held = keysSaved[name]?.values.first
            if type == "keys.share" && held == nil {
                send(error: "NOT_FOUND", reason: "No agent has that key.", id: id, on: connection, close: false)
                return
            }
            if type == "keys.remove" && !asked.contains(where: { keysSaved[name]?[$0] != nil }) {
                send(error: "NOT_FOUND", reason: "That key isn't there any more.", id: id, on: connection, close: false)
                return
            }
            for agent in asked {
                if keysFail.contains(agent) {
                    failed.append(["profile_id": agent, "reason": "Couldn't save it for this agent."])
                } else if type == "keys.set" {
                    if let label = data["label"] as? String { keysLabels[name] = label }
                    if let group = data["group"] as? String { keysOwnGroups[name] = group }
                    keysSaved[name, default: [:]][agent] = data["value"] as? String ?? ""
                    done.append(agent)
                } else if type == "keys.share" {
                    keysSaved[name, default: [:]][agent] = held
                    done.append(agent)
                } else if keysSaved[name]?.removeValue(forKey: agent) != nil {
                    done.append(agent)
                }
            }
        default:
            return
        }
        var reply: [String: Any] = ["key": keyEntry(name), "failed": failed, "restart": done.filter(keysRestart.contains)]
        reply[type == "keys.remove" ? "removed" : "changed"] = done
        send(type: type + ".result", id: id, data: reply, on: connection)
    }

    /// A plugin that knows AIML API (false: an older one, which answers as before).
    var aimlapi = true

    static var aimlModels: [[String: Any]] {
        [["id": "deepseek/flash", "name": "DeepSeek Flash", "maker": "deepseek", "maker_name": "DeepSeek AI", "created": 3,
          "context": 1048576, "input": 0.0675, "output": 0.27, "free": false, "reasoning": true, "vision": true,
          "files": true, "web_search": true, "audio": false, "zdr": true, "discount": 0.55, "popular": 1,
          "description": "Quick and cheap.", "max_output": 393216],
         ["id": "openai/big", "name": "Big", "maker": "openai", "maker_name": "Open AI", "created": 2,
          "context": 200000, "input": 3, "output": 15, "free": false]]
    }

    /// Hearing replies (docs/voice.md §2).
    var voiceSettings: [String: Any] = ["speak": "off", "engine": "iphone", "rate": 0.5]
    var hermesVoiceAvailable = true
    var chatSpeak: [String: String] = [:]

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

    // MARK: Projects (docs/projects.md, protocol.md §33)

    /// Each project as the plugin keeps it: `project_id`, `name`, `icon`, `goal`, `chats`, `added` (Board task
    /// ids), `updated_at`. Nil acts like a plugin from before projects.
    var projects: [[String: Any]]?
    /// What `projects.get` adds to the Board tasks: hand-offs, files and what needs you, by project.
    var projectHandoffs: [String: [[String: Any]]] = [:]
    var projectFiles: [String: [[String: Any]]] = [:]
    var projectNeeds: [String: [[String: Any]]] = [:]
    /// The chat each agent's Lekora chat is on (`session_id` "current"); else `currentChat`.
    var projectCurrent: [String: String] = [:]
    /// Set, `/new` moves the chat on to this conversation, as Hermes does.
    var newChatSession: String?
    /// `chats.list` is refused (a phone that can't learn which chat an agent is on).
    var refusesChatsList = false
    /// False acts like a plugin from before the user could add files to a project (and its documents).
    var canAddFiles = true
    /// The next `projects.files.add` is done, but the connection breaks before the answer.
    var breaksAfterAddingFile = false
    var projectDocuments: [String: [[String: Any]]] = [:]

    func announceProjectsChanged() { push(type: "projects.changed", data: [:]) }

    private func projectSummary(_ kept: [String: Any]) -> [String: Any] {
        let chats = kept["chats"] as? [[String: String]] ?? []
        let tasks = projectTasks(kept)
        let needs = projectNeeds[kept["project_id"] as? String ?? ""] ?? []
        var summary = kept
        summary["added"] = nil
        summary["instance_id"] = instanceId
        summary["profile_id"] = chats.first?["profile_id"] ?? "default"
        summary["created_at"] = 1_800_000_000.0
        summary["agents"] = Array(Set(chats.compactMap { $0["profile_id"] })).sorted()
        summary["tasks_done"] = tasks.filter { $0["status"] as? String == "done" }.count
        summary["tasks_total"] = tasks.count
        summary["needs_you"] = needs.count
        summary["working"] = tasks.filter { $0["status"] as? String == "working" }.count
        return summary
    }

    private func projectTasks(_ kept: [String: Any]) -> [[String: Any]] {
        let added = (kept["added"] as? [String] ?? []).compactMap { id -> [String: Any]? in
            guard let task = try? kanbanTask(id) else { return nil }
            let status = task["status"] as? String ?? "todo"
            let shown = ["done": "done", "running": "working", "blocked": "blocked"][status] ?? "waiting"
            var row: [String: Any] = ["board": "default", "task_id": id, "title": task["title"] ?? "", "status": shown,
                                      "added": "board"]
            if let assignee = task["assignee"] as? String { row["profile_id"] = assignee }
            return row
        }
        return added + (projectHandoffs[kept["project_id"] as? String ?? ""] ?? [])
    }

    private func answerProjects(_ type: String, _ data: [String: Any], id: String?, on connection: NWConnection) {
        func refuse(_ code: String, _ reason: String) { send(error: code, reason: reason, id: id, on: connection, close: false) }
        guard var kept = projects else { return refuse("INVALID_MESSAGE", "Unknown message type: \(type)") }
        func reply(_ result: [String: Any]) { send(type: type + ".result", id: id, data: result, on: connection) }
        func changed() { send(type: "projects.changed", data: [:], on: connection) }
        func index() -> Int? { kept.firstIndex { $0["project_id"] as? String == data["project_id"] as? String } }
        func take(_ chat: [String: String]) {
            for i in kept.indices {
                kept[i]["chats"] = (kept[i]["chats"] as? [[String: String]] ?? []).filter { $0 != chat }
            }
        }
        switch type {
        case "projects.list":
            reply(["projects": kept.map(projectSummary)])
        case "projects.get":
            guard let i = index() else { return refuse("UNKNOWN_PROJECT", "That project isn't there any more.") }
            let mine = kept[i]["chats"] as? [[String: String]] ?? []
            let found: [[String: Any]] = mine.compactMap { ref in
                guard var chat = (chats + everyChat).first(where: { $0["session_id"] as? String == ref["session_id"] }) else { return nil }
                chat["profile_id"] = ref["profile_id"]
                chat["instance_id"] = instanceId
                return chat
            }
            let pid = kept[i]["project_id"] as? String ?? ""
            var detail: [String: Any] = ["project": projectSummary(kept[i]), "chats": found, "tasks": projectTasks(kept[i]),
                                         "files": projectFiles[pid] ?? [], "needs": projectNeeds[pid] ?? []]
            if canAddFiles {
                detail["can_add_files"] = true
                detail["documents"] = projectDocuments[pid] ?? []
            }
            reply(detail)
        case "projects.files.add":
            guard canAddFiles else { return refuse("INVALID_MESSAGE", "Unknown message type: \(type)") }
            guard index() != nil, let pid = data["project_id"] as? String else {
                return refuse("UNKNOWN_PROJECT", "That project isn't there any more.")
            }
            guard let fileId = data["file_id"] as? String, var file = storedFiles[fileId]?.meta else {
                return refuse("UNKNOWN_FILE", "That file isn't here")
            }
            var files = projectFiles[pid] ?? []
            if let old = data["replaces"] as? String {
                let added = { (id: String) in files.contains { $0["file_id"] as? String == id && $0["added"] as? Bool == true } }
                guard added(old) || added(fileId) else { return refuse("UNKNOWN_FILE", "That file isn't in this project.") }
                files.removeAll { $0["file_id"] as? String == old }
            }
            file["added"] = true
            file["at"] = 1_800_000_000.0
            files.removeAll { $0["file_id"] as? String == fileId }
            files.insert(file, at: 0)
            projectFiles[pid] = files
            if breaksAfterAddingFile {
                breaksAfterAddingFile = false
                connection.cancel()
                return
            }
            reply(["project_id": pid, "file": file])
            changed()
        case "projects.files.remove":
            guard canAddFiles else { return refuse("INVALID_MESSAGE", "Unknown message type: \(type)") }
            guard index() != nil, let pid = data["project_id"] as? String else {
                return refuse("UNKNOWN_PROJECT", "That project isn't there any more.")
            }
            let fileId = data["file_id"] as? String ?? ""
            var files = projectFiles[pid] ?? []
            guard files.contains(where: { $0["file_id"] as? String == fileId && $0["added"] as? Bool == true }) else {
                return refuse("UNKNOWN_FILE", "That file isn't in this project.")
            }
            files.removeAll { $0["file_id"] as? String == fileId }
            projectFiles[pid] = files
            reply(["project_id": pid, "file_id": fileId])
            changed()
        case "projects.create":
            let name = data["name"] as? String ?? ""
            guard !name.isEmpty, name.count <= 60 else { return refuse("INVALID_REQUEST", "Give the project a name.") }
            var made: [String: Any] = ["project_id": "pr_\(kept.count + 1)", "name": name, "icon": data["icon"] as? String ?? "📁",
                                       "goal": data["goal"] as? String ?? "", "chats": [[String: String]](),
                                       "added": [String](), "updated_at": 1_800_000_100.0 + Double(kept.count)]
            if let chat = data["chat"] as? [String: String] {
                take(chat)
                made["chats"] = [chat]
            }
            kept.insert(made, at: 0)
            projects = kept
            reply(["project": projectSummary(made)])
            changed()
        case "projects.update":
            guard let i = index() else { return refuse("UNKNOWN_PROJECT", "That project isn't there any more.") }
            for key in ["name", "icon", "goal"] where data[key] != nil { kept[i][key] = data[key] }
            projects = kept
            reply(["project": projectSummary(kept[i])])
            changed()
        case "projects.delete":
            guard let i = index() else { return refuse("UNKNOWN_PROJECT", "That project isn't there any more.") }
            kept.remove(at: i)
            projects = kept
            reply(["project_id": data["project_id"] ?? ""])
            changed()
        case "projects.assign":
            guard let profile = data["profile_id"] as? String, var session = data["session_id"] as? String,
                  data.keys.contains("project_id") else { return refuse("INVALID_REQUEST", "Missing fields") }
            if session == "current" { session = projectCurrent[profile] ?? currentChat }
            let chat = ["profile_id": profile, "session_id": session]
            let target = data["project_id"] as? String
            if target != nil, index() == nil { return refuse("UNKNOWN_PROJECT", "That project isn't there any more.") }
            take(chat)
            if target != nil, let i = index() { kept[i]["chats"] = (kept[i]["chats"] as? [[String: String]] ?? []) + [chat] }
            projects = kept
            reply(["profile_id": profile, "session_id": session, "project_id": target.map { $0 as Any } ?? NSNull()])
            changed()
        case "projects.task":
            guard let i = index() else { return refuse("UNKNOWN_PROJECT", "That project isn't there any more.") }
            let task = data["task_id"] as? String ?? ""
            guard (try? kanbanTask(task)) != nil else { return refuse("UNKNOWN_TASK", "That task isn't there any more.") }
            var added = (kept[i]["added"] as? [String] ?? []).filter { $0 != task }
            if data["on"] as? Bool == true { added.append(task) }
            kept[i]["added"] = added
            projects = kept
            reply(["project": projectSummary(kept[i])])
            changed()
        default:
            refuse("INVALID_MESSAGE", "Unknown message type: \(type)")
        }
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

    /// The board (docs/kanban.md): its tasks (card fields, plus the ones only an opened task has; `board`
    /// when it isn't the default one), and comments per task.
    var kanbanTasks: [[String: Any]] = []
    var kanbanComments: [String: [[String: Any]]] = [:]
    /// (the task waited on, the task that waits)
    var kanbanLinks: [(parent: String, child: String)] = []
    var kanbanFiles: [String: [(meta: [String: Any], data: Data)]] = [:]
    var kanbanLogs: [String: String] = [:]
    var kanbanWarnings: [String: [[String: Any]]] = [:]
    /// A task's history, after "Created".
    var kanbanEvents: [String: [[String: Any]]] = [:]
    var kanbanBoards: [[String: Any]] = [["slug": "default", "name": "Default"]]
    var kanbanCurrent = "default"
    /// Copies of deleted tasks (the plugin keeps one before deleting).
    var kanbanDeleted: [[String: Any]] = []
    /// An instance whose plugin is from before the new board: no new messages, no new fields.
    var olderBoardPlugin = false
    var kanbanMoves: [String: [String]] = ["triage": ["todo", "ready", "archived"], "todo": ["ready", "archived"],
                                           "ready": ["todo", "blocked", "done", "archived"],
                                           "running": ["ready", "blocked", "archived"], "blocked": ["ready", "archived"],
                                           "review": ["ready", "done", "archived"],
                                           "done": ["ready", "archived"], "archived": ["todo"]]

    /// Something changed on the board elsewhere (an agent, Hermes).
    func sendKanbanChanged(_ taskIds: [String]) {
        lock.lock(); let open = connections.filter { $0.state == .ready }; lock.unlock()
        for connection in open { send(type: "kanban.changed", data: ["board": "default", "task_ids": taskIds], on: connection) }
    }

    private struct KanbanRefusal: Error { let code: String; let reason: String }
    private static let unknownTask = KanbanRefusal(code: "UNKNOWN_TASK", reason: "That task isn't on this board any more")

    private func kanbanTask(_ id: Any?) throws -> [String: Any] {
        guard let id = id as? String, let task = kanbanTasks.first(where: { $0["id"] as? String == id }) else { throw Self.unknownTask }
        return task
    }

    /// The fields a card has, as the plugin sends them (null where there's nothing).
    private func kanbanCard(_ id: String) throws -> [String: Any] {
        let task = try kanbanTask(id)
        let status = task["status"] as? String ?? "todo"
        var card: [String: Any] = [:]
        for key in ["id", "title", "status", "assignee", "created_at", "started_at", "completed_at", "summary"] {
            card[key] = task[key] ?? NSNull()
        }
        card["running_since"] = status == "running" ? task["running_since"] ?? NSNull() : NSNull()
        card["priority"] = task["priority"] ?? 0
        card["comments"] = kanbanComments[id]?.count ?? 0
        let parents = kanbanLinks.filter { $0.child == id }.compactMap { link in kanbanTasks.first { $0["id"] as? String == link.parent } }
        let open = parents.filter { !["done", "archived"].contains($0["status"] as? String ?? "") }.count
        card["waits_on"] = open
        guard !olderBoardPlugin else { return card }
        for key in ["due_at", "block_kind", "model"] { card[key] = task[key] ?? NSNull() }
        card["failures"] = task["failures"] ?? 0
        card["attachments"] = kanbanFiles[id]?.count ?? 0
        card["steps"] = parents.isEmpty ? NSNull() : ["done": parents.count - open, "total": parents.count] as [String: Any]
        card["needs"] = status == "blocked" ? task["needs"] ?? task["body"] ?? NSNull() : NSNull()
        return card
    }

    private func updateKanban(_ id: String, _ change: (inout [String: Any]) -> Void) throws -> [String: Any] {
        guard let index = kanbanTasks.firstIndex(where: { $0["id"] as? String == id }) else { throw Self.unknownTask }
        change(&kanbanTasks[index])
        return try kanbanCard(id)
    }

    private func kanbanBoard(_ slug: Any?) throws -> String {
        guard let slug = slug as? String, !slug.isEmpty else { return kanbanCurrent }
        guard kanbanBoards.contains(where: { $0["slug"] as? String == slug }) else {
            throw KanbanRefusal(code: "UNKNOWN_BOARD", reason: "There's no such board")
        }
        return slug
    }

    private func kanbanIds(on board: String) -> [String] {
        kanbanTasks.filter { ($0["board"] as? String ?? "default") == board }.compactMap { $0["id"] as? String }
    }

    private func kanbanCounts(_ board: String) -> [String: Int] {
        kanbanTasks.filter { ($0["board"] as? String ?? "default") == board }
            .reduce(into: [:]) { $0[$1["status"] as? String ?? "todo", default: 0] += 1 }
    }

    private func kanbanBoardList() -> [[String: Any]] {
        kanbanBoards.map { board in
            let slug = board["slug"] as? String ?? ""
            var row: [String: Any] = ["slug": slug, "name": board["name"] ?? slug, "icon": board["icon"] ?? NSNull(),
                                      "current": slug == kanbanCurrent]
            guard !olderBoardPlugin else { return row }
            row["color"] = board["color"] ?? NSNull()
            row["description"] = board["description"] ?? NSNull()
            row["open"] = kanbanCounts(slug).filter { !["done", "archived"].contains($0.key) }.values.reduce(0, +)
            return row
        }
    }

    private static let olderBoardMessages: Set<String> = ["kanban.board", "kanban.task", "kanban.create", "kanban.edit", "kanban.move",
                                                          "kanban.assign", "kanban.comment", "kanban.link", "kanban.stop"]

    private func answerKanban(_ type: String, _ data: [String: Any], id: String?, on connection: NWConnection) {
        do {
            guard !olderBoardPlugin || Self.olderBoardMessages.contains(type) else {
                throw KanbanRefusal(code: "INVALID_MESSAGE", reason: "Unknown message type: \(type)")
            }
            send(type: type + ".result", id: id, data: try kanbanResult(type, data), on: connection)
        } catch let refusal as KanbanRefusal {
            send(error: refusal.code, reason: refusal.reason, id: id, on: connection, close: false)
        } catch {
            send(error: "KANBAN_UNAVAILABLE", reason: "\(error)", id: id, on: connection, close: false)
        }
    }

    private func kanbanResult(_ type: String, _ data: [String: Any]) throws -> [String: Any] {
        if type == "kanban.models" {
            return ["providers": [["slug": "openrouter", "name": "OpenRouter", "models": ["demo/fast", "demo/smart"]]]]
        }
        if type == "kanban.board.create" {
            guard let name = data["name"] as? String, !name.trimmingCharacters(in: .whitespaces).isEmpty else {
                throw KanbanRefusal(code: "INVALID_BOARD", reason: "Give the board a name")
            }
            let slug = name.lowercased().replacingOccurrences(of: " ", with: "-")
            var board: [String: Any] = ["slug": slug, "name": name]
            for key in ["description", "icon", "color"] {
                if let text = data[key] as? String, !text.isEmpty { board[key] = text }
            }
            kanbanBoards.append(board)
            return ["board": slug, "boards": kanbanBoardList()]
        }
        let board = try kanbanBoard(data["board"])
        switch type {
        case "kanban.board":
            let archived = data["archived"] as? Bool ?? false
            let tasks = try kanbanIds(on: board).map(kanbanCard).filter { archived || $0["status"] as? String != "archived" }
            let columns = ["triage", "todo", "ready", "running", "blocked", "review", "done"].map { ["key": $0, "label": $0.capitalized] }
            var result: [String: Any] = ["board": board, "boards": kanbanBoardList(), "columns": columns, "moves": kanbanMoves, "tasks": tasks]
            if !olderBoardPlugin { result["counts"] = kanbanCounts(board) }
            return result
        case "kanban.board.edit", "kanban.board.archive", "kanban.board.use":
            if type == "kanban.board.edit", let index = kanbanBoards.firstIndex(where: { $0["slug"] as? String == board }) {
                for key in ["name", "description", "icon", "color"] {
                    guard let text = data[key] as? String else { continue }  // not sent: left alone
                    kanbanBoards[index][key] = text.isEmpty ? nil : text
                }
            } else if type == "kanban.board.archive" {
                guard board != "default" else {
                    throw KanbanRefusal(code: "INVALID_BOARD", reason: "the 'default' board cannot be removed")
                }
                kanbanBoards.removeAll { $0["slug"] as? String == board }
                if kanbanCurrent == board { kanbanCurrent = "default" }
            } else if type == "kanban.board.use" {
                kanbanCurrent = board
            }
            return ["board": board, "boards": kanbanBoardList()]
        case "kanban.search":
            return try searchKanban(board, data)
        case "kanban.bulk":
            let results = (data["task_ids"] as? [String] ?? []).map { taskId -> [String: Any] in
                var one = data["fields"] as? [String: Any] ?? [:]
                one["board"] = board
                one["task_id"] = taskId
                do {
                    _ = try kanbanResult(data["change"] as? String ?? "", one)
                    return ["task_id": taskId, "ok": true]
                } catch {
                    return ["task_id": taskId, "ok": false, "reason": (error as? KanbanRefusal)?.reason ?? "\(error)"]
                }
            }
            return ["board": board, "results": results]
        case "kanban.create":
            return ["board": board, "task": try createKanban(board, data)]
        default:
            break
        }

        let task = try kanbanTask(data["task_id"])
        let taskId = task["id"] as? String ?? ""
        let status = task["status"] as? String ?? "todo"
        switch type {
        case "kanban.task":
            return ["board": board].merging(try kanbanDetail(task)) { $1 }
        case "kanban.log":
            guard let text = kanbanLogs[taskId] else {
                throw KanbanRefusal(code: "NO_LOG", reason: "This task hasn't been worked on yet, so there's no log.")
            }
            return ["board": board, "text": text, "truncated": false]
        case "kanban.file":
            let file = try kanbanFile(data["attachment_id"], on: taskId)
            let offset = data["offset"] as? Int ?? 0
            let end = min(offset + fileChunk, file.data.count)
            return ["offset": offset, "data": file.data.subdata(in: offset..<end).base64EncodedString(), "size": file.data.count,
                    "done": end >= file.data.count]
        case "kanban.assist":
            let action = data["action"] as? String ?? ""
            var result: [String: Any] = ["board": board, "task_id": taskId, "action": action, "ok": true, "reason": NSNull()]
            if action == "estimate" {
                result.merge(["tokens": 45_000, "size": "S", "why": "One small change."]) { $1 }
                return result
            }
            guard status == "triage" else {
                throw KanbanRefusal(code: "MOVE_REFUSED", reason: "Hermes does that only while a task is in “To Sort Out”")
            }
            _ = try updateKanban(taskId) { $0["status"] = "todo" }
            if action == "decompose" { result["made"] = 2 }
            return result
        case "kanban.delete":
            guard status != "running" else {
                throw KanbanRefusal(code: "MOVE_REFUSED", reason: "It's running now; stop it first, then delete it")
            }
            kanbanDeleted.append(try kanbanDetail(task))
            kanbanTasks.removeAll { $0["id"] as? String == taskId }
            kanbanLinks.removeAll { $0.parent == taskId || $0.child == taskId }
            return ["board": board, "task_id": taskId]
        default:
            return ["board": board, "task": try changeKanban(type, taskId, status, data)]
        }
    }

    private func changeKanban(_ type: String, _ taskId: String, _ status: String, _ data: [String: Any]) throws -> [String: Any] {
        switch type {
        case "kanban.move":
            let to = data["status"] as? String ?? ""
            if to == status { return try kanbanCard(taskId) }
            guard kanbanMoves[status]?.contains(to) == true else {
                throw KanbanRefusal(code: "MOVE_REFUSED", reason: "It waits on tasks that aren't done")
            }
            return try updateKanban(taskId) {
                $0["status"] = to
                $0["note"] = data["note"] ?? NSNull()
                if to == "blocked" { $0["needs"] = data["note"] ?? NSNull() }
            }
        case "kanban.edit":
            // Only what was sent changes; null clears a due date, model or thinking level.
            return try updateKanban(taskId) { task in
                if let title = data["title"] as? String { task["title"] = title }
                if let body = data["body"] as? String { task["body"] = body }
                if let priority = data["priority"] as? Int { task["priority"] = priority }
                for key in ["due_at", "model", "effort"] where data[key] != nil { task[key] = data[key] }
                if data["model"] != nil { task["provider"] = data["provider"] ?? NSNull() }
            }
        case "kanban.assign":
            if status == "running", data["stop"] as? Bool != true {
                throw KanbanRefusal(code: "MOVE_REFUSED", reason: "It's running now; stop it first, then assign it")
            }
            let assignee = try kanbanAssignee(data["assignee"])
            return try updateKanban(taskId) {
                $0["assignee"] = assignee
                if status == "running" { $0["status"] = "ready" }
            }
        case "kanban.comment":
            comment(on: taskId, data["body"])
            return try kanbanCard(taskId)
        case "kanban.answer":
            guard ["blocked", "review", "scheduled"].contains(status) else {
                throw KanbanRefusal(code: "MOVE_REFUSED", reason: "It isn't waiting for an answer any more")
            }
            comment(on: taskId, data["text"])
            return try updateKanban(taskId) { $0["status"] = "ready" }
        case "kanban.attach":
            guard let stored = storedFiles[data["file_id"] as? String ?? ""] else {
                throw KanbanRefusal(code: "UNKNOWN_FILE", reason: "That file isn't here")
            }
            let next = kanbanFiles.values.flatMap { $0 }.count + 1
            kanbanFiles[taskId, default: []].append((meta: [
                "id": next, "name": stored.meta["name"] ?? "file", "mime": stored.meta["mime"] ?? "application/octet-stream",
                "size": stored.data.count, "by": "Phillip", "created_at": 1_794_800_000], data: stored.data))
            return try kanbanCard(taskId)
        case "kanban.detach":
            let file = try kanbanFile(data["attachment_id"], on: taskId)
            kanbanFiles[taskId]?.removeAll { $0.meta["id"] as? Int == file.meta["id"] as? Int }
            return try kanbanCard(taskId)
        case "kanban.link":
            let parent = try kanbanTask(data["parent_id"])["id"] as? String ?? ""
            kanbanLinks.removeAll { $0.parent == parent && $0.child == taskId }
            if data["remove"] as? Bool != true { kanbanLinks.append((parent: parent, child: taskId)) }
            return try kanbanCard(taskId)
        case "kanban.stop":
            guard status == "running" else { throw KanbanRefusal(code: "MOVE_REFUSED", reason: "It isn't running") }
            return try updateKanban(taskId) { $0["status"] = "blocked"; $0["needs"] = "Stopped from Lekora" }
        default:
            throw KanbanRefusal(code: "INVALID_MESSAGE", reason: "Unknown message type: \(type)")
        }
    }

    private func createKanban(_ board: String, _ data: [String: Any]) throws -> [String: Any] {
        guard let title = data["title"] as? String, !title.isEmpty else {
            throw KanbanRefusal(code: "INVALID_TASK", reason: "A task needs a title")
        }
        let newId = "t_\(kanbanTasks.count + 1)"
        var task: [String: Any] = ["id": newId, "title": title, "status": data["triage"] as? Bool == true ? "triage" : "todo", "board": board,
                                   "assignee": try kanbanAssignee(data["assignee"]), "priority": data["priority"] ?? 0,
                                   "created_at": 1_794_800_000 + kanbanTasks.count, "created_by": "Phillip"]
        for key in ["body", "due_at", "model", "provider", "effort", "goal", "max_minutes", "skills"] { task[key] = data[key] }
        for parent in data["parents"] as? [String] ?? [] {
            _ = try kanbanTask(parent)
            kanbanLinks.append((parent: parent, child: newId))
        }
        kanbanTasks.append(task)
        return try kanbanCard(newId)
    }

    private func searchKanban(_ board: String, _ data: [String: Any]) throws -> [String: Any] {
        let words = (data["query"] as? String ?? "").lowercased().split(separator: " ").map(String.init)
        let wanted = data["status"] as? String
        let offset = data["offset"] as? Int ?? 0, limit = data["limit"] as? Int ?? 60
        var found: [[String: Any]] = []
        for taskId in kanbanIds(on: board) {
            let task = try kanbanTask(taskId)
            let status = task["status"] as? String ?? "todo"
            guard wanted.map({ $0 == status }) ?? (status != "archived") else { continue }
            // Sent: only that agent's (null: nobody's). Not sent: everyone's.
            if data["assignee"] != nil, task["assignee"] as? String != data["assignee"] as? String { continue }
            let title = (task["title"] as? String ?? "").lowercased()
            let texts = [task["body"] as? String, task["result"] as? String].compactMap { $0 }
                + (kanbanComments[taskId] ?? []).compactMap { $0["body"] as? String }
            let everything = ([title, taskId] + texts).joined(separator: " ").lowercased()
            guard words.allSatisfy(everything.contains) else { continue }
            var card = try kanbanCard(taskId)
            if !words.allSatisfy(title.contains) {
                card["match"] = texts.first { text in words.contains { text.lowercased().contains($0) } } ?? NSNull()
            }
            found.append(card)
        }
        func done(_ card: [String: Any]) -> Bool { card["status"] as? String == "done" }
        found = found.filter { !done($0) } + found.filter(done)  // open ones first
        return ["board": board, "tasks": Array(found.dropFirst(offset).prefix(limit)), "more": found.count > offset + limit]
    }

    private func kanbanDetail(_ task: [String: Any]) throws -> [String: Any] {
        let taskId = task["id"] as? String ?? ""
        var card = try kanbanCard(taskId)
        for key in ["body", "result", "last_error"] { card[key] = task[key] ?? NSNull() }
        card["failures"] = task["failures"] ?? 0
        func brief(_ ids: [String]) -> [[String: Any]] {
            ids.compactMap { other in kanbanTasks.first { $0["id"] as? String == other } }
                .map { ["id": $0["id"] ?? "", "title": $0["title"] ?? "", "status": $0["status"] ?? ""] }
        }
        let history: [[String: Any]] = [["id": 1, "kind": "created", "created_at": 1_794_700_000, "summary": "Created"]]
        var detail: [String: Any] = [
            "comments": kanbanComments[taskId] ?? [],
            "runs": [["id": 1, "profile": "default", "status": "done", "outcome": "completed", "started_at": 1_794_700_000,
                      "ended_at": 1_794_700_600, "summary": "Did the thing", "error": NSNull()]],
            "parents": brief(kanbanLinks.filter { $0.child == taskId }.map(\.parent)),
            "children": brief(kanbanLinks.filter { $0.parent == taskId }.map(\.child)),
            "events": history + (kanbanEvents[taskId] ?? [])]
        if !olderBoardPlugin {
            for key in ["provider", "effort", "skills", "max_minutes", "created_by"] { card[key] = task[key] ?? NSNull() }
            card["goal"] = task["goal"] as? Bool ?? false
            detail["attachments"] = (kanbanFiles[taskId] ?? []).map(\.meta)
            detail["warnings"] = kanbanWarnings[taskId] ?? []
            detail["has_log"] = kanbanLogs[taskId] != nil
        }
        detail["task"] = card
        return detail
    }

    private func kanbanFile(_ attachmentId: Any?, on taskId: String) throws -> (meta: [String: Any], data: Data) {
        guard let file = kanbanFiles[taskId]?.first(where: { $0.meta["id"] as? Int == attachmentId as? Int }) else {
            throw KanbanRefusal(code: "UNKNOWN_FILE", reason: "That file isn't on this task any more")
        }
        return file
    }

    private func kanbanAssignee(_ value: Any?) throws -> Any {
        guard let who = value as? String, !who.isEmpty else { return NSNull() }
        guard profiles.contains(where: { $0["profile_id"] == who }) else {
            throw KanbanRefusal(code: "UNKNOWN_PROFILE", reason: "There's no such agent on this Hermes instance")
        }
        return who
    }

    private func comment(on taskId: String, _ body: Any?) {
        kanbanComments[taskId, default: []].append(["id": (kanbanComments[taskId]?.count ?? 0) + 1, "author": "Phillip",
                                                    "body": body ?? "", "created_at": 1_794_800_000])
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
    /// A login card whose save isn't known yet ("pending"), or didn't work ("failed"); nil = "saved".
    var loginSaveStatus: String?
    /// The ack of a switched model card says Hermes confirmed it (plugins since 2026-12-24).
    var confirmsSwitches = false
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

    /// The Vault (docs/vault.md). `hasVault`: `hello.ack` says `vault: true` (false acts like an older plugin).
    var hasVault = false
    /// Private (docs/private-chats-wire.md). `hasPrivate`: `hello.ack` has `private` (false: an older plugin). Each
    /// request is answered with what's set for its type ({} if nothing), or refused with that error `data`.
    var hasPrivate = false
    var privateAnswers: [String: [String: Any]] = [:]
    var privateRefusals: [String: [String: Any]] = [:]
    /// One saved item in one agent's vault, as the plugin keeps it apart.
    struct VaultSaved {
        var profile: String
        var handle: String
        var kind = "login"
        var label = ""
        var website: String? = nil
        var username: String? = nil
        var password = ""
        /// What looking up its sign-in page found: `status`, `website`, `entered`.
        var check: [String: String]? = nil
    }
    var vaultSaved: [VaultSaved] = []
    var vaultUnreadable: [String] = []
    /// Refuses the next vault request with this (code, reason).
    var vaultRefusal: (code: String, reason: String)?
    private var vaultHandles = 0

    /// Logins with the same website and user name are one entry across agents; cards and addresses one each.
    private func vaultEntries() -> [[String: Any]] {
        var order: [String] = []
        var groups: [String: [VaultSaved]] = [:]
        for saved in vaultSaved where !vaultUnreadable.contains(saved.profile) {
            let key = saved.kind == "login" ? "\(saved.website ?? "") \(saved.username ?? "")" : saved.profile + "/" + saved.handle
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(saved)
        }
        return order.map { key in
            let group = groups[key]!
            var entry: [String: Any] = ["kind": group[0].kind, "label": group[0].label,
                                        "refs": group.map { ["profile_id": $0.profile, "handle": $0.handle] },
                                        "agents": group.map(\.profile)]
            if let website = group[0].website { entry["website"] = website }
            if let username = group[0].username { entry["username"] = username }
            if let check = group[0].check { entry["check"] = check }
            return entry
        }
    }

    private func vaultIndices(_ data: [String: Any]) -> [Int]? {
        let refs = data["refs"] as? [[String: Any]] ?? []
        let found = refs.compactMap { ref in
            vaultSaved.firstIndex { $0.profile == ref["profile_id"] as? String && $0.handle == ref["handle"] as? String }
        }
        return found.count == refs.count && !refs.isEmpty ? found : nil
    }

    private func answerVault(_ type: String, _ data: [String: Any], id: String?, on connection: NWConnection) {
        if let refusal = vaultRefusal {
            vaultRefusal = nil
            send(error: refusal.code, reason: refusal.reason, id: id, on: connection, close: false)
            return
        }
        func gone() { send(error: "NOT_FOUND", reason: "That has changed or been removed. Refresh and try again.",
                           id: id, on: connection, close: false) }
        switch type {
        case "vault.list":
            send(type: "vault.list.result", id: id, data: ["items": vaultEntries(), "unreadable": vaultUnreadable], on: connection)
        case "vault.reveal":
            guard let found = vaultIndices(data) else { return gone() }
            let passwords = found.map { vaultSaved[$0].password }
            send(type: "vault.reveal.result", id: id,
                 data: ["password": passwords[0], "differs": passwords.contains { $0 != passwords[0] }], on: connection)
        case "vault.save":
            var old: [Int] = []
            if data["refs"] != nil {
                guard let found = vaultIndices(data) else { return gone() }
                old = found
            }
            let typedSite = data["website"] as? String ?? ""
            let website = VaultList.origin(typedSite) ?? typedSite  // as Hermes: only the site is kept
            let username = data["username"] as? String ?? ""
            let agents = data["agents"] as? [String] ?? []
            guard !agents.isEmpty, let password = data["password"] as? String ?? old.first.map({ vaultSaved[$0].password }) else {
                return send(error: "INVALID_REQUEST", reason: "Choose at least one agent", id: id, on: connection, close: false)
            }
            // With no password on a change, each agent keeps its own.
            let typed = data["password"] as? String
            let before = old.map { vaultSaved[$0] }
            let label = before.first?.label ?? website
            let going = Set(before.map { $0.profile + "/" + $0.handle })
            vaultSaved.removeAll {
                going.contains($0.profile + "/" + $0.handle)
                    || agents.contains($0.profile) && $0.website == website && $0.username == username
            }
            for agent in agents {
                vaultHandles += 1
                vaultSaved.append(VaultSaved(profile: agent, handle: "new\(vaultHandles)", label: label, website: website,
                                             username: username,
                                             password: typed ?? before.first { $0.profile == agent }?.password ?? password))
            }
            let item = vaultEntries().first { $0["website"] as? String == website && $0["username"] as? String == username }
            send(type: "vault.save.result", id: id, data: ["item": item ?? [:]], on: connection)
        case "vault.check.dismiss":
            guard let found = vaultIndices(data) else { return gone() }
            for index in found { vaultSaved[index].check = nil }
            send(type: "vault.check.dismiss.result", id: id, data: [:], on: connection)
        case "vault.remove":
            guard let found = vaultIndices(data) else { return gone() }
            for index in found.sorted(by: >) { vaultSaved.remove(at: index) }
            send(type: "vault.remove.result", id: id, data: ["removed": found.count], on: connection)
        default:
            break
        }
    }

    /// An older plugin: a sign-in it has finished is forgotten, so handing it over again is refused.
    var forgetsSignIns = false

    /// An agent's skills (docs/skills.md).
    var skillList: [[String: Any]] = [["name": "golf", "description": "My golf notes", "source": "local", "enabled": true, "essential": false],
                                      ["name": "hermes-agent", "description": "How Hermes works", "source": "builtin", "enabled": true, "essential": true]]

    /// Every analytics.get received (docs/analytics.md).
    var analyticsAsked: [[String: Any]] = []

    /// Group chats (docs/group-chats.md), as the host lists them.
    var groups: [[String: Any]] = []
    /// `group.details`: Writer has said something, on a model whose price Hermes doesn't know.
    var partialCost = false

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
        if let messageSession { data["session"] = messageSession }
        if let clientId = clientIds[event.seq] { data["client_id"] = clientId }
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
    /// The same for profile.delete.
    var ignoreDeletes = false
    /// What the instance says about an agent being created or deleted right now; nil acts like an older plugin.
    var agentsChanging: Bool? = false
    /// Refuses to save the user's name.
    var failUserName = false

    /// The connection drops; the host keeps running, so the app can come straight back.
    func dropConnections() {
        lock.lock()
        let open = connections
        connections.removeAll()
        lock.unlock()
        open.forEach { $0.cancel() }
    }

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
            var data: [String: Any] = ["profiles": profiles]
            if let agentsChanging { data["profile_op_running"] = agentsChanging }
            send(type: "profiles.changed", data: data, on: connection)
        }
    }

    var endpoint: String { "ws://127.0.0.1:\(port)" }

    /// Every envelope the app sent, in order.
    var received: [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return _received
    }

    /// Requests whose work is done but whose reply never arrives: the connection drops instead (once each).
    var loseReplies: Set<String> = []
    /// Skill files by "agent/name" (skill.get, skill.save).
    var skillFiles: [String: String] = [:]
    /// false: a plugin that saves an edit whatever version it started from.
    var checksSkillVersions = true

    func received(type: String) -> [[String: Any]] {
        received.filter { $0["type"] as? String == type }
    }

    // MARK: Sending reliably (docs/message-delivery.md)

    /// Remembers message ids for good and says when the replay is over; false acts like the plugin before that.
    var resendSafe = true
    /// Messages get lost on the way: the host never sees them.
    var losesMessages = false
    /// A message with these words breaks the connection, every time.
    var breaksOn: String?
    /// Messages arrive, but the answers get lost.
    var losesAnswers = false
    /// The connection drops at `hello`, every time (a gateway going down); or `hello` never gets an answer.
    var dropsHello = false
    var ignoresHello = false
    /// Nothing gets through any more, and nobody says so (needs `answersPings: false`).
    var isSilent = false
    /// Sends "recent" even to a phone that has most of it.
    var sendsRecent = false
    /// The connection drops (once) after this many missed messages, or pieces of a file.
    var cutsReplayAfter: Int?
    var cutsUploadAfter: Int?
    private var clientIds: [Int: String] = [:]
    /// false: the host answers pings itself, so `isSilent` can stop it.
    private let answersPings: Bool

    init(instanceId: String = "inst_test", instanceName: String = "Test Host", answersPings: Bool = true) throws {
        self.answersPings = answersPings
        self.instanceId = instanceId
        self.instanceName = instanceName
        let parameters = NWParameters.tcp
        let webSocket = NWProtocolWebSocket.Options()
        webSocket.autoReplyPing = answersPings  // the app's route probe is a WebSocket ping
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
        connection.receiveMessage { [weak self] data, context, _, error in
            guard let self, error == nil else { return }
            if !self.answersPings, let frame = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                as? NWProtocolWebSocket.Metadata, frame.opcode == .ping {
                if !self.isSilent {
                    let pong = NWConnection.ContentContext(identifier: "pong", metadata: [NWProtocolWebSocket.Metadata(opcode: .pong)])
                    connection.send(content: data, contentContext: pong, isComplete: true, completion: .contentProcessed { _ in })
                }
            } else if self.isSilent {
                // Lost.
            } else if let data, !data.isEmpty,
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

        if let type = message["type"] as? String, type.hasPrefix("setup."), hasSetup {
            answerSetup(type, data, id: id, on: connection)
            return
        }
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
            if ignoresHello { return }
            if dropsHello {
                connection.cancel()
                return
            }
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
                if sinceRev > 0, !sendsRecent {
                    ack["replay"] = "changes"
                    replay = history.filter { rev(of: $0.seq) > sinceRev }.sorted { rev(of: $0.seq) < rev(of: $1.seq) }
                } else {
                    ack["replay"] = "recent"
                    let ids = Set(history.map(\.profile))
                    let keep = Set(ids.flatMap { id in history.filter { $0.profile == id }.suffix(recentLimit).map(\.seq) })
                    replay = history.filter { keep.contains($0.seq) }
                }
                ack["rev"] = currentRev
                if resendSafe { ack["resend_safe"] = true }
                if messageTime != nil { ack["message_times"] = true }
                ack["read"] = Dictionary(uniqueKeysWithValues: profiles.compactMap { $0["profile_id"] }.map { ($0, readMarkers[$0] ?? 0) })
            }
            if let helloEndpoints { ack["endpoints"] = helloEndpoints }
            if let statusUpdates { ack["status_updates"] = statusUpdates }
            if let continuityAllowed { ack["continuity_allowed"] = continuityAllowed }
            if let agentsChanging { ack["profile_op_running"] = agentsChanging }
            if hasVault { ack["vault"] = true }
            if hasKeys { ack["keys"] = true }
            if hasSetup { ack["setup"] = true }
            if hasPrivate { ack["private"] = ["pin_set": true, "rev": 0, "can_reset": false] }
            if let restartBoot {
                ack["restart"] = true
                ack["boot"] = restartBoot
                if restartPending { ack["restarting"] = true }
            }
            if multiChat, data["multi_chat"] as? Bool == true {
                let mains = profiles.compactMap { $0["profile_id"] }
                let extras = Set(history.map(\.profile) + liveChatFacts.keys).filter { ChatKey($0).isExtra }.sorted()
                ack["chats"] = (mains + extras).map(liveChat)
            }
            send(type: "hello.ack", id: id, data: ack, on: connection)
            for (sent, event) in replay.enumerated() {
                if let cutsReplayAfter, sent == cutsReplayAfter {
                    self.cutsReplayAfter = nil
                    queue.asyncAfter(deadline: .now() + 0.2) { connection.cancel() }
                    return
                }
                send(type: "chat.message", data: legacyHello ? ["seq": event.seq, "role": event.role, "text": event.text] : messageData(event),
                     profileId: event.profile, on: connection)
            }
            if resendSafe, let rev = ack["rev"] { send(type: "replay.done", id: id, data: ["rev": rev], on: connection) }

        case "history.fetch":
            let profile = chatKey(of: message)
            let before = data["before_seq"] as? Int ?? Int.max
            let limit = data["limit"] as? Int ?? 100
            let older = history.filter { $0.profile == profile && $0.seq < before }
            let page = older.suffix(limit)
            send(type: "history.page", id: id, data: [
                "messages": page.map { messageData($0) }, "has_more": older.count > page.count,
            ], profileId: profile, on: connection)

        case "models.catalog" where data["provider"] as? String == "aimlapi":
            let listed = data["models"] as? [String] ?? []
            send(type: "models.catalog.result", id: id, data: [
                "provider": "aimlapi", "complete": aimlapi,
                "models": aimlapi ? Self.aimlModels : listed.map { ["id": $0, "name": $0] }],
                 profileId: message["profile_id"] as? String, on: connection)

        case "models.catalog":
            send(type: "models.catalog.result", id: id, data: [
                "provider": data["provider"] as? String ?? "", "complete": true,
                "models": [["id": "deepseek/v4", "name": "DeepSeek V4", "maker": "deepseek", "maker_name": "DeepSeek",
                            "created": 2, "context": 1048576, "input": 0.08, "output": 0.5, "free": false,
                            "reasoning": true, "vision": true],
                           ["id": "meta/llama:free", "name": "Llama", "maker": "meta", "maker_name": "Meta",
                            "created": 1, "context": 131072, "input": 0, "output": 0, "free": true]]],
                 profileId: message["profile_id"] as? String, on: connection)

        case "models.hosts" where aimlapi && data["provider"] as? String == "aimlapi":
            send(type: "models.hosts.result", id: id, data: [
                "model": data["model"] as? String ?? "", "provider": "aimlapi",
                "hosts": [["name": "DeepSeek", "tag": "deepseek", "input": 0.0675, "output": 0.27, "default": true],
                          ["name": "opentree", "tag": "opentree", "input": 0.1, "output": 0.4]],
                "routing": routing], profileId: message["profile_id"] as? String, on: connection)

        case "models.hosts":
            send(type: "models.hosts.result", id: id, data: [
                "model": data["model"] as? String ?? "",
                "hosts": [["name": "Wafer", "tag": "wafer/us", "input": 0.038, "output": 0.5, "quantization": "mxfp4", "uptime": 99.7]],
                "routing": routing], profileId: message["profile_id"] as? String, on: connection)

        case "models.routing.set":
            routing = ["mode": data["mode"] as? String ?? "", "hosts": data["hosts"] as? [String] ?? []]
            if data["provider"] as? String == "aimlapi" {
                if let sort = data["sort"] as? String { routing["sort"] = sort }
                routing["no_training"] = data["no_training"] as? Bool ?? false
            }
            var reply = routing
            reply["backup"] = "/home/x/.hermes/lekora-backups/config/bruce/config.yaml.20261109-120000"
            send(type: "models.routing.set.result", id: id, data: reply,
                 profileId: message["profile_id"] as? String, on: connection)

        case "models.backups.get", "models.backups.set":
            answerBackups(message["type"] as? String ?? "", data, profile: message["profile_id"] as? String ?? "",
                          id: id, on: connection)

        case "voice.call_model.get":
            send(type: "voice.call_model.get.result", id: id, data: aimlapi ? ["aimlapi": true] : [:],
                 profileId: message["profile_id"] as? String, on: connection)

        case "user.name.set":
            if failUserName {
                send(error: "UNAVAILABLE", reason: "The disk is full.", id: id, on: connection, close: false)
                return
            }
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
            if action == "new", let fresh = newChatSession {
                currentChat = fresh
                pushMessage(["seq": 900, "role": "system", "text": "New session", "rev": 9000, "session": fresh],
                            profile: message["profile_id"] as? String ?? "default")
            }
            if ["new", "undo"].contains(action), asksBeforeNewChat {  // Hermes' "Confirm /…" card
                let seq = (history.map(\.seq).max() ?? 0) + 1
                cards[seq] = ["kind": "confirm", "id": "c_new\(seq)", "status": "pending", "title": "/\(action)",
                              "description": "This starts a fresh session.", "choices": ["once", "always", "cancel"]]
                history.append((seq: seq, role: "confirm", text: "/\(action)", profile: message["profile_id"] as? String ?? "default"))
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
            if status == "pending", cards[seq]?["kind"] as? String == "login" {
                if data["choice"] as? String == "not_now" {
                    status = "not_now"
                } else if (data["username"] as? String ?? "").trimmingCharacters(in: .whitespaces).isEmpty {
                    send(error: "INVALID_ANSWER", reason: "Enter a username or email", id: id, on: connection, close: false)
                    return
                } else {
                    status = loginSaveStatus ?? "saved"
                }
                if status != "pending" { updateCard(seq: seq, ["status": status]) }
                send(type: "prompt.respond.ack", id: id, data: ["card_id": cardId, "status": status], on: connection)
                return
            }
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
                if confirmsSwitches {
                    send(type: "prompt.respond.ack", id: id, data: ["card_id": cardId, "status": status, "switched": true], on: connection)
                    return
                }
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
        case "vault.list", "vault.reveal", "vault.save", "vault.remove", "vault.check.dismiss":
            answerVault(message["type"] as? String ?? "", data, id: id, on: connection)
        case "hermes.restart.status":
            send(type: "hermes.restart.status.result", id: id,
                 data: ["busy": restartBusy, "background": restartBackground, "restarting": restartPending], on: connection)

        case "hermes.restart":
            if let code = restartRefusal {
                send(error: code, reason: "Refused.", id: id, on: connection, close: false)
                return
            }
            // Another run than the phone named: that restart is done.
            restartPending = data["boot"] as? String == restartBoot
            send(type: "hermes.restart.result", id: id,
                 data: ["restarting": restartPending, "busy": restartBusy], on: connection)

        case "keys.check", "keys.list", "keys.set", "keys.remove", "keys.share":
            answerKeys(message["type"] as? String ?? "", data, id: id, on: connection)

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
            if forgetsSignIns, received(type: "mcp.signin.finish").count > 1 {
                return send(error: "UNKNOWN_FLOW", reason: "That sign-in isn't open any more", id: id, on: connection, close: false)
            }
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
        case "skill.get", "skill.save":
            let type = message["type"] as? String ?? "", agent = message["profile_id"] as? String ?? ""
            let content = data["content"] as? String ?? ""
            let name = data["name"] as? String ?? SkillDocument(content)?.value("name") ?? ""
            let key = "\(agent)/\(name)", there = skillFiles[key]
            let skill: [String: Any] = ["name": name, "description": "", "source": "local", "enabled": true]
            if type == "skill.get" {
                guard let there else { return send(error: "UNKNOWN_SKILL", reason: "That skill isn't there any more", id: id, on: connection, close: false) }
                return send(type: "skill.get.result", id: id, data: ["skill": skill, "content": there], on: connection)
            }
            if data["create"] as? Bool == true, there != nil {
                return send(error: "SKILL_EXISTS", reason: "\(name) already exists; pick another name", id: id, on: connection, close: false)
            }
            if checksSkillVersions, let base = data["base"] as? String, let there, there != content, SkillDocument.fingerprint(there) != base {
                return send(error: "SKILL_CHANGED", reason: "\(name) has changed since you opened it", id: id, on: connection, close: false)
            }
            skillFiles[key] = content
            send(type: "skill.save.result", id: id, data: ["skill": skill], on: connection)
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
                            ["profile_id": "writer", "usage": partialCost ? ["input_tokens": 300, "output_tokens": 40] : [:]]],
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
            let profile = chatKey(of: message)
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
            if ignoreDeletes { return }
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
            if let cutsUploadAfter, stored.data.count >= cutsUploadAfter * fileChunk {
                self.cutsUploadAfter = nil
                connection.cancel()
                return
            }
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
            var settings = voiceSettings
            let chat = message["chat_id"] as? String
            if let chat { settings["speak"] = chatSpeak[chat] ?? "off" }  // each chat's own, like the plugin
            send(type: "voice.settings.get.result", id: id,
                 data: ["settings": settings, "hermes_voice": ["available": hermesVoiceAvailable, "provider": "elevenlabs"]],
                 profileId: chat ?? message["profile_id"] as? String, on: connection)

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
            var settings = data["settings"] as? [String: Any] ?? voiceSettings
            let chat = message["chat_id"] as? String
            if let chat {
                chatSpeak[chat] = settings["speak"] as? String
                var shared = settings
                shared["speak"] = voiceSettings["speak"]
                voiceSettings = shared
            } else {
                voiceSettings = settings
            }
            settings["speak"] = chat.flatMap { chatSpeak[$0] } ?? voiceSettings["speak"]
            send(type: "voice.settings.set.result", id: id, data: ["settings": settings],
                 profileId: chat ?? message["profile_id"] as? String, on: connection)

        case "chats.list":
            if refusesChatsList { return send(error: "UNAVAILABLE", reason: "No", id: id, on: connection, close: false) }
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

        case "chat.open":
            let sid = data["session_id"] as? String ?? ""
            if otherAppSessions.contains(sid), continuityAllowed != true {
                send(error: "NEEDS_PERMISSION", reason: "This chat started in another app.", id: id, on: connection, close: false)
                return
            }
            send(type: "chat.open.result", id: id, data: ["chat_id": opensChat, "session_id": sid, "created": true],
                 profileId: message["profile_id"] as? String, on: connection)

        case "continuity.allow":
            continuityAllowed = true
            send(type: "continuity.allow.result", id: id,
                 data: ["allowed": true, "changed": "Added lekora-owner to Hermes' admin list in Default's settings. Backup: lekora-backups/config/default/config-1.yaml"],
                 on: connection)

        case "projects.list", "projects.get", "projects.create", "projects.update", "projects.delete",
             "projects.assign", "projects.task", "projects.files.add", "projects.files.remove":
            answerProjects(message["type"] as? String ?? "", data, id: id, on: connection)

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
        case let type? where type.hasPrefix("private."):
            if let refusal = privateRefusals[type] {
                send(type: "error", id: id, data: refusal, on: connection)
            } else {
                send(type: type + ".result", id: id, data: privateAnswers[type] ?? [:], on: connection)
            }

        case let type? where type.hasPrefix("kanban."):
            answerKanban(type, data, id: id, on: connection)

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
            if losesMessages { return }
            if let breaksOn, data["text"] as? String == breaksOn {
                connection.cancel()
                return
            }
            if resendSafe, let known = clientIds.first(where: { $0.value == id })?.key,
               let event = history.first(where: { $0.seq == known }) {
                // Had it already: only the answer again.
                send(type: "chat.message", data: messageData(event), profileId: event.profile, on: connection)
                return
            }
            let text = data["text"] as? String ?? ""
            let reply = "\(profile) says: \(text)"
            let seq = (history.last?.seq ?? 0) + 1
            let chat = chatKey(of: message)
            if let project = data["project_id"] as? String { chatProjects[chat] = project }
            clientIds[seq] = id
            history.append((seq, "user", text, chat))
            history.append((seq + 1, "assistant", reply, chat))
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
            if losesAnswers { return }
            send(type: "chat.message", data: echo, profileId: chat, on: connection)
            send(type: "chat.message", data: messageData(history[history.count - 1]),
                 profileId: chat, on: connection)

        default:
            break
        }
    }

    private func send(type: String, id: String? = nil, data: [String: Any], profileId: String? = nil, on connection: NWConnection) {
        if type.hasSuffix(".result"), loseReplies.remove(String(type.dropLast(".result".count))) != nil {
            connection.cancel()
            return
        }
        var envelope: [String: Any] = [
            "v": 1, "id": id ?? UUID().uuidString, "type": type,
            "instance_id": pretendInstanceId ?? instanceId, "ts": "2026-11-07T21:05:00Z", "data": data,
        ]
        if let profileId {
            // A chat's key stands for its agent and, from a plugin with several chats, its `chat_id`.
            let chat = ChatKey(profileId)
            envelope["profile_id"] = chat.profileId
            if multiChat, let chatId = chat.chatId { envelope["chat_id"] = chatId }
        }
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

extension GatewayClient {
    /// After a dropped connection: waits until it's noticed, then connects again.
    @MainActor
    func comesBack(within timeout: TimeInterval = 5) async -> Bool {
        minimumRetryInterval = 0
        _ = await waitUntil(timeout: timeout) { !isOnline }
        await resumeSavedSession()
        return isOnline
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
