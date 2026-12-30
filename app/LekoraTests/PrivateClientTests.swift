import XCTest
import UIKit
import ImageIO
import UniformTypeIdentifiers
@testable import Lekora

/// The phone's side of Private (docs/private-chats-wire.md), against a stand-in instance.
@MainActor
final class PrivateClientTests: XCTestCase {
    private var fake: FakePrivateTransport!
    private var client: PrivateClient!

    private let chatId = "harbor.p-" + String(repeating: "a", count: 32)
    private let projectId = "pp_" + String(repeating: "b", count: 32)

    override func setUp() async throws {
        fake = FakePrivateTransport()
        client = PrivateClient(transport: fake)
        let project = projectJSON()
        let chat = chatJSON()
        fake.answers["private.list"] = { _ in ["projects": [project], "chats": [chat], "capabilities": ["talk", "lookup"]] }
    }

    // MARK: - Shapes

    private func projectJSON(_ name: String = "The Question", id: String? = nil, chats: Int = 1) -> [String: Any] {
        ["project_id": id ?? projectId, "name": name, "goal": "", "created_at": "2026-12-28T10:00:00+00:00",
         "updated_at": "2026-12-28T10:00:00+00:00", "chats": chats, "files": 0]
    }

    private func chatJSON(_ id: String? = nil, title: String = "Ring ideas") -> [String: Any] {
        ["chat_id": id ?? chatId, "profile_id": "harbor", "project_id": projectId, "title": title, "preview": "",
         "created_at": "2026-12-28T10:00:00+00:00", "updated_at": "2026-12-28T10:00:00+00:00", "working": false]
    }

    private func message(_ seq: Int, _ role: String, _ text: String, chat: String? = nil,
                         extra: [String: Any] = [:]) -> [String: Any] {
        var message: [String: Any] = ["seq": seq, "chat_id": chat ?? chatId, "profile_id": "harbor", "role": role,
                                      "text": text, "at": "2026-12-28T10:00:00.123456+00:00"]
        message.merge(extra) { _, new in new }
        return message
    }

    private func history(_ messages: [[String: Any]], more: Bool = false, working: Bool = false,
                         draft: [String: Any]? = nil) -> [String: Any] {
        var page: [String: Any] = ["chat_id": chatId, "messages": messages, "more": more, "working": working]
        page["draft"] = draft
        return page
    }

    private func unlockAndLoad() async throws {
        try await client.unlock("123456")
        try await client.refresh()
    }

    /// Holds a request's answer until the test lets it go.
    private final class Gate {
        private var waiting: CheckedContinuation<Void, Never>?
        private(set) var reached = false
        func wait() async {
            await withCheckedContinuation { continuation in
                waiting = continuation
                reached = true
            }
        }
        func open() { waiting?.resume(); waiting = nil }
    }

    private func until(_ gate: Gate) async {
        while !gate.reached { await Task.yield() }
    }

    private func assertThrows(_ code: String, _ work: () async throws -> Void,
                              file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await work()
            XCTFail("Nothing thrown", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? PrivateError)?.code, code, file: file, line: line)
        }
    }

    private func texts(_ chat: String? = nil) -> [String] { client.thread(chat ?? chatId).messages.map(\.text) }

    // MARK: - PIN and lock

    func testLockedAsksForNothing() async {
        await assertThrows("PRIVATE_LOCKED") { try await client.refresh() }
        await assertThrows("PRIVATE_LOCKED") { try await client.send(chatId, text: "hello") }
        await assertThrows("PRIVATE_LOCKED") { try await client.open(chatId) }
        await assertThrows("PRIVATE_LOCKED") { _ = try await client.upload(Data([1]), name: "a", toProject: projectId) }
        XCTAssertEqual(fake.types, [])
        XCTAssertTrue(client.threads.isEmpty)
    }

    func testPinStateAndWrongPin() async throws {
        fake.answers["private.status"] = { _ in ["pin_set": true, "unlocked": false, "wait_seconds": 0, "can_reset": false] }
        let state = try await client.refreshPinState()
        XCTAssertTrue(state.pin_set)

        fake.answers["private.unlock"] = { _ in
            throw PrivateError(code: "PIN_WRONG", reason: "Wrong PIN.", waitSeconds: 0, triesLeft: 3)
        }
        let wrong = await client.pinAnswer { try await self.client.unlock("000000") }
        XCTAssertEqual(wrong, .wrong(triesLeft: 3))
        XCTAssertFalse(client.unlocked)

        fake.answers["private.unlock"] = { _ in
            throw PrivateError(code: "PIN_WAIT", reason: "Wait.", waitSeconds: 60)
        }
        let wait = await client.pinAnswer { try await self.client.unlock("000000") }
        XCTAssertEqual(wait, .wait(seconds: 60))

        fake.answers["private.unlock"] = nil
        let right = await client.pinAnswer { try await self.client.unlock("123456") }
        XCTAssertEqual(right, .ok)
        XCTAssertTrue(client.unlocked)
        XCTAssertEqual(client.pinState?.unlocked, true)
        XCTAssertEqual(fake.last("private.unlock")?["pin"] as? String, "123456")
    }

    func testResetSaysItErases() async throws {
        try await client.resetPinErasingEverything(to: "654321")
        XCTAssertEqual(fake.last("private.pin.reset")?["erase"] as? Bool, true)
        XCTAssertEqual(fake.last("private.pin.reset")?["new"] as? String, "654321")
        XCTAssertTrue(client.unlocked)
    }

    func testLockWipesEverything() async throws {
        try await unlockAndLoad()
        let question = message(1, "user", "a secret")
        let page = history([question])
        fake.answers["private.history"] = { _ in page }
        try await client.open(chatId)
        let fresh = client.newChat(in: projectId, with: "harbor")

        await client.lock().value

        XCTAssertFalse(client.unlocked)
        XCTAssertFalse(client.loaded)
        XCTAssertTrue(client.projects.isEmpty)
        XCTAssertTrue(client.chats.isEmpty)
        XCTAssertTrue(client.threads.isEmpty)
        XCTAssertTrue(client.projectFiles.isEmpty)
        XCTAssertTrue(client.agents.isEmpty)
        XCTAssertTrue(client.capabilities.isEmpty)
        XCTAssertFalse(client.isNew(fresh))
        XCTAssertEqual(fake.types.last, "private.lock")
    }

    func testAnAnswerAfterLockingIsDropped() async throws {
        try await unlockAndLoad()
        let gate = Gate()
        let page = history([message(1, "user", "a secret")])
        fake.answers["private.history"] = { _ in await gate.wait(); return page }
        let opening = Task { try await client.open(chatId) }
        await until(gate)
        client.lock()
        gate.open()
        await assertThrows("PRIVATE_LOCKED") { try await opening.value }
        XCTAssertTrue(client.threads.isEmpty)
    }

    func testAnUnlockThatFinishesAfterLockingIsLockedAgain() async throws {
        let gate = Gate()
        fake.answers["private.unlock"] = { _ in await gate.wait(); return [:] }
        let unlocking = Task { try await client.unlock("123456") }
        await until(gate)
        await client.lock().value
        gate.open()
        await assertThrows("PRIVATE_LOCKED") { try await unlocking.value }
        XCTAssertFalse(client.unlocked)
        while fake.types.filter({ $0 == "private.lock" }).count < 2 { await Task.yield() }
    }

    func testLosingTheConnectionOrBeingLockedElsewhereWipes() async throws {
        try await unlockAndLoad()
        client.connectionLost()
        XCTAssertFalse(client.unlocked)
        XCTAssertTrue(client.chats.isEmpty)

        client.receive(FakePrivateTransport.push("private.message", ["message": message(1, "assistant", "late")]))
        XCTAssertTrue(client.threads.isEmpty)

        try await unlockAndLoad()
        client.receive(FakePrivateTransport.push("private.locked"))
        XCTAssertFalse(client.unlocked)
        XCTAssertTrue(client.projects.isEmpty)
    }

    func testTheInstanceSayingLockedWipes() async throws {
        try await unlockAndLoad()
        fake.answers["private.history"] = { _ in throw PrivateError.locked }
        await assertThrows("PRIVATE_LOCKED") { try await client.open(chatId) }
        XCTAssertFalse(client.unlocked)
        XCTAssertTrue(client.chats.isEmpty)
    }

    // MARK: - Talking

    func testANewChatIsMadeByItsFirstMessage() async throws {
        try await unlockAndLoad()
        let id = client.newChat(in: projectId, with: "harbor")
        XCTAssertNotNil(id.range(of: #"^harbor\.p-[0-9a-f]{32}$"#, options: .regularExpression))
        XCTAssertEqual(PrivateClient.profileId(of: id), "harbor")
        try await client.open(id)
        XCTAssertNil(fake.last("private.history"), "nothing to read yet")

        fake.answers["private.send"] = { [self] sent in
            ["chat_id": id, "message": message(1, "user", sent["text"] as? String ?? "", chat: id,
                                               extra: ["client_id": sent["client_id"] as? String ?? ""])]
        }
        try await client.send(id, text: "  Find a ring  ")

        XCTAssertEqual(fake.last("private.send")?["project_id"] as? String, projectId)
        XCTAssertNil(fake.last("private.send")?["files"])
        XCTAssertFalse(client.isNew(id))
        XCTAssertEqual(client.chat(id)?.title, "Find a ring")
        XCTAssertEqual(client.chats.first?.chat_id, id)
        XCTAssertEqual(client.project(projectId)?.chats, 2)
        XCTAssertEqual(texts(id), ["Find a ring"])
        XCTAssertTrue(client.thread(id).pending.isEmpty)
        XCTAssertTrue(client.thread(id).working)
        XCTAssertNotNil(client.thread(id).messages.first?.date, "the wire's fractions of a second read")

        client.receive(FakePrivateTransport.push("private.draft", ["chat_id": id, "draft_id": "d1", "text": "Look"]))
        XCTAssertEqual(client.thread(id).draft?.text, "Look")
        client.receive(FakePrivateTransport.push("private.message", ["message":
            message(2, "assistant", "Looking.", chat: id, extra: ["reply_to": 1, "draft_id": "d1"])]))
        XCTAssertNil(client.thread(id).draft)
        XCTAssertFalse(client.thread(id).working)
        XCTAssertEqual(client.chat(id)?.preview, "Looking.")

        client.receive(FakePrivateTransport.push("private.draft", ["chat_id": id, "draft_id": "d1", "text": "Look"]))
        XCTAssertNil(client.thread(id).draft, "a late draft of a saved reply doesn't come back")
    }

    /// A job's (or a call's) result answers no question, so it mustn't end the reply that is still being written.
    func testAJobResultLeavesAReplyBeingWrittenAlone() async throws {
        try await unlockAndLoad()
        client.receive(FakePrivateTransport.push("private.message", ["message": message(1, "user", "Find a ring")]))
        client.receive(FakePrivateTransport.push("private.draft",
                                                 ["chat_id": chatId, "draft_id": "d1", "text": "Look"]))
        client.receive(FakePrivateTransport.push("private.message", ["message":
            message(2, "assistant", "The price dropped.", extra: ["job_id": "j1"])]))

        XCTAssertEqual(client.thread(chatId).draft?.text, "Look")
        XCTAssertTrue(client.thread(chatId).working)
        XCTAssertEqual(client.thread(chatId).messages.map(\.text), ["Find a ring", "The price dropped."])
        client.receive(FakePrivateTransport.push("private.draft",
                                                 ["chat_id": chatId, "draft_id": "d1", "text": "Looking"]))
        XCTAssertEqual(client.thread(chatId).draft?.text, "Looking", "the same reply still streams")
    }

    /// The client hands job news to the jobs screens, and a lock empties them.
    func testJobNewsReachesTheJobsAndGoesOnLock() async throws {
        try await unlockAndLoad()
        let job: [String: Any] = ["id": "j1", "profile_id": "harbor", "chat_id": chatId, "prompt": "Watch it",
                                  "schedule": ["kind": "background", "display": "Now"], "state": "scheduled",
                                  "enabled": true, "running": false, "repeat": ["completed": 0]]
        client.receive(FakePrivateTransport.push("private.job.changed", ["job": job]))
        XCTAssertEqual(client.jobs.jobs.map(\.id), ["j1"])

        await client.lock().value
        XCTAssertTrue(client.jobs.jobs.isEmpty)
    }

    func testAReplySitsUnderItsQuestion() async throws {
        try await unlockAndLoad()
        var seq = 0
        fake.answers["private.send"] = { [self] sent in
            seq += 1
            return ["chat_id": chatId, "message": message(seq, "user", sent["text"] as? String ?? "",
                                                          extra: ["client_id": sent["client_id"] as? String ?? ""])]
        }
        try await client.send(chatId, text: "one")
        try await client.send(chatId, text: "two")
        client.receive(FakePrivateTransport.push("private.message", ["message":
            message(3, "assistant", "first reply", extra: ["reply_to": 1])]))
        XCTAssertEqual(texts(), ["one", "first reply", "two"])
        XCTAssertTrue(client.thread(chatId).working, "the second is still waiting")

        client.receive(FakePrivateTransport.push("private.message", ["message":
            message(2, "notice", "That reply was interrupted. Send it again.",
                    extra: ["notice": "interrupted", "reply_to": 2])]))
        XCTAssertEqual(texts(), ["one", "first reply", "two", "That reply was interrupted. Send it again."])
        XCTAssertFalse(client.thread(chatId).working)
        XCTAssertEqual(Set(client.thread(chatId).messages.map(\.id)).count, 4)
    }

    func testAFailedMessageCanBeSentAgainWithTheSameId() async throws {
        try await unlockAndLoad()
        fake.answers["private.send"] = { _ in throw PrivateError(code: "TIMEOUT", reason: "No answer.") }
        await assertThrows("TIMEOUT") { try await client.send(chatId, text: "hello") }
        let waiting = try XCTUnwrap(client.thread(chatId).pending.first)
        XCTAssertEqual(waiting.failure, "No answer.")

        fake.answers["private.send"] = { [self] sent in
            ["chat_id": chatId, "message": message(1, "user", "hello",
                                                   extra: ["client_id": sent["client_id"] as? String ?? ""])]
        }
        try await client.retry(waiting.client_id, in: chatId)
        XCTAssertEqual(fake.last("private.send")?["client_id"] as? String, waiting.client_id)
        XCTAssertTrue(client.thread(chatId).pending.isEmpty)
        XCTAssertEqual(texts(), ["hello"])
    }

    // MARK: - Voice memos

    private func memoInstance() {
        let project = projectJSON()
        let chat = chatJSON()
        fake.answers["private.list"] = { _ in
            ["projects": [project], "chats": [chat], "capabilities": ["talk", "lookup", "memos"]]
        }
    }

    /// A memo as `sendMemo` hands it over.
    private func sendMemo(_ words: String, id: String) async throws -> PrivateMemo {
        var memo = PrivateMemo(rate: 24_000)
        memo.words = words
        client.keep(memo, for: id)
        try await client.send(chatId, text: words, id: id)
        return memo
    }

    func testAVoiceMemosRecordingGoesWithItsWordsAndComesBack() async throws {
        memoInstance()
        try await unlockAndLoad()
        takesUploads(as: fileJSON())
        let note: [String: Any] = ["file_id": "v1", "duration": 0, "waveform": [Double]()]
        fake.answers["private.send"] = { [self] sent in
            ["chat_id": chatId, "message": message(1, "user", "buy peonies",
                                                   extra: ["client_id": "m1", "voice": note])]
        }
        let before = fake.types.count
        let memo = try await sendMemo("buy peonies", id: "m1")

        XCTAssertEqual(Array(fake.types.dropFirst(before)),
                       ["private.file.begin", "private.file.chunk", "private.send"], "never ended: not a file")
        XCTAssertEqual(fake.last("private.file.begin")?["voice_for"] as? String, "m1")
        XCTAssertEqual(fake.last("private.file.begin")?["chat_id"] as? String, chatId)
        let voice = fake.last("private.send")?["voice"] as? [String: Any]
        XCTAssertEqual(voice?["upload_id"] as? String, "u1")
        XCTAssertNil(fake.last("private.send")?["files"])
        XCTAssertNil(client.memos["m1"])
        let kept = try XCTUnwrap(client.thread(chatId).messages.first?.voice)
        XCTAssertEqual(client.keptRecording(kept), memo.wav())

        // After a lock it's read from the instance again.
        client.lock()
        XCTAssertNil(client.keptRecording(kept))
        try await unlockAndLoad()
        let page = history([message(1, "user", "buy peonies", extra: ["client_id": "m1", "voice": note])])
        fake.answers["private.history"] = { _ in page }
        try await client.open(chatId)
        XCTAssertEqual(client.thread(chatId).messages.first?.voice, kept)
        fake.answers["private.file.read"] = { _ in
            ["file_id": "v1", "offset": 0, "data": memo.wav().base64EncodedString(), "size": 44, "done": true]
        }
        let read = try await client.recording(kept)
        XCTAssertEqual(read, memo.wav())
    }

    func testAMemoThatFailedKeepsItsRecordingForTheNextTry() async throws {
        memoInstance()
        try await unlockAndLoad()
        takesUploads(as: fileJSON())
        fake.answers["private.send"] = { _ in throw PrivateError(code: "TIMEOUT", reason: "No answer.") }
        await assertThrows("TIMEOUT") { _ = try await sendMemo("hello", id: "m1") }
        XCTAssertNotNil(client.memos["m1"])

        fake.answers["private.send"] = { [self] _ in
            ["chat_id": chatId, "message": message(1, "user", "hello", extra: ["client_id": "m1"])]
        }
        try await client.retry("m1", in: chatId)
        XCTAssertEqual(fake.types.filter { $0 == "private.file.begin" }.count, 2)
        XCTAssertNotNil(fake.last("private.send")?["voice"])
    }

    func testAnOlderInstanceGetsOnlyTheMemosWords() async throws {
        try await unlockAndLoad()
        fake.answers["private.send"] = { [self] _ in
            ["chat_id": chatId, "message": message(1, "user", "buy peonies", extra: ["client_id": "m1"])]
        }
        _ = try await sendMemo("buy peonies", id: "m1")
        XCTAssertNil(fake.last("private.file.begin"))
        XCTAssertNil(fake.last("private.send")?["voice"])
        XCTAssertNotNil(client.memos["m1"], "still to be played from this phone")
        XCTAssertEqual(texts(), ["buy peonies"])
    }

    func testARefusedCommandIsNotKeptAndStopIsItsOwnRequest() async throws {
        try await unlockAndLoad()
        fake.answers["private.send"] = { _ in
            throw PrivateError(code: "NOT_SUPPORTED", reason: "I can't do that from a private chat yet.")
        }
        await assertThrows("NOT_SUPPORTED") { try await client.send(chatId, text: "/new") }
        XCTAssertTrue(client.thread(chatId).pending.isEmpty)

        fake.answers["private.stop"] = { [self] _ in ["chat_id": chatId, "stopped": true] }
        let before = fake.types.filter { $0 == "private.send" }.count
        try await client.send(chatId, text: "/stop")
        XCTAssertEqual(fake.types.last, "private.stop")
        XCTAssertEqual(fake.types.filter { $0 == "private.send" }.count, before)
    }

    func testHistoryAndEarlierPages() async throws {
        try await unlockAndLoad()
        let latest = history([message(3, "user", "three"), message(4, "assistant", "four", extra: ["reply_to": 3])],
                             more: true, working: true, draft: ["draft_id": "d9", "text": "still going"])
        let earlier = history([message(1, "user", "one"), message(2, "assistant", "two", extra: ["reply_to": 1])])
        fake.answers["private.history"] = { data in data["before"] == nil ? latest : earlier }
        try await client.open(chatId)
        XCTAssertEqual(client.thread(chatId).draft?.text, "still going")
        XCTAssertTrue(client.thread(chatId).more)

        try await client.loadEarlier(chatId)
        XCTAssertEqual(fake.last("private.history")?["before"] as? Int, 3)
        XCTAssertEqual(texts(), ["one", "two", "three", "four"])
        XCTAssertFalse(client.thread(chatId).more)

        try await client.open(chatId)
        XCTAssertEqual(texts(), ["one", "two", "three", "four"], "reading again keeps the earlier pages")
        XCTAssertFalse(client.thread(chatId).more)
    }

    func testWhatIsPushedWhileHistoryIsOnItsWayWins() async throws {
        try await unlockAndLoad()
        let gate = Gate()
        let old = history([message(1, "user", "one")], working: true, draft: ["draft_id": "d1", "text": "half"])
        fake.answers["private.history"] = { _ in await gate.wait(); return old }
        let opening = Task { try await client.open(chatId) }
        await until(gate)
        client.receive(FakePrivateTransport.push("private.message", ["message":
            message(2, "assistant", "whole", extra: ["reply_to": 1, "draft_id": "d1"])]))
        client.receive(FakePrivateTransport.push("private.typing", ["chat_id": chatId, "active": false]))
        gate.open()
        try await opening.value
        XCTAssertEqual(texts(), ["one", "whole"])
        XCTAssertNil(client.thread(chatId).draft)
        XCTAssertFalse(client.thread(chatId).working)
    }

    // MARK: - Files

    func testUploadInPiecesAndReadFromMemory() async throws {
        try await unlockAndLoad()
        let project = projectJSON()
        fake.answers["private.project.get"] = { _ in ["project": project, "chats": [], "files": []] }
        try await client.openProject(projectId)
        var received = Data()
        fake.answers["private.file.begin"] = { _ in ["upload_id": "u1", "chunk_size": 4] }
        fake.answers["private.file.chunk"] = { sent in
            received.append(Data(base64Encoded: sent["data"] as? String ?? "") ?? Data())
            return ["upload_id": "u1", "received": received.count]
        }
        fake.answers["private.file.end"] = { _ in
            ["file": ["file_id": "f1", "name": "ring.png", "mime": "image/png", "size": 10, "kind": "image",
                      "source": "upload", "created_at": "2026-12-28T10:00:00+00:00"]]
        }
        let bytes = Data("0123456789".utf8)
        var steps: [Double] = []
        let file = try await client.upload(bytes, name: "ring.png", mime: "image/png", toProject: projectId) {
            steps.append($0)
        }
        XCTAssertEqual(received, bytes)
        XCTAssertEqual(fake.types.filter { $0 == "private.file.chunk" }.count, 3)
        XCTAssertEqual(steps.last, 1)
        XCTAssertNil(fake.last("private.file.begin")?["chat_id"])
        XCTAssertEqual(client.projectFiles[projectId]?.map(\.file_id), ["f1"])
        XCTAssertEqual(client.project(projectId)?.files, 1)

        let kept = try await client.data(for: file)
        XCTAssertEqual(kept, bytes)
        XCTAssertNil(fake.last("private.file.read"), "it's in memory already")

        let other = PrivateFile(file_id: "f2", name: "note", size: 6)
        fake.answers["private.file.read"] = { sent in
            let offset = sent["offset"] as? Int ?? 0
            let all = Data("abcdef".utf8)
            let part = all.subdata(in: offset..<min(offset + 4, all.count))
            return ["file_id": "f2", "offset": offset, "data": part.base64EncodedString(), "size": 6,
                    "done": offset + part.count == all.count]
        }
        let read = try await client.data(for: other)
        XCTAssertEqual(read, Data("abcdef".utf8))

        client.connectionLost()
        await assertThrows("PRIVATE_LOCKED") { _ = try await client.data(for: file) }
    }

    func testAFileOverFiftyMegabytesIsNotStarted() async throws {
        try await unlockAndLoad()
        let big = Data(count: PrivateClient.maxFileBytes + 1)
        await assertThrows("FILE_TOO_LARGE") { _ = try await client.upload(big, name: "big", toChat: chatId) }
        XCTAssertNil(fake.last("private.file.begin"))
    }

    // MARK: - The project's files, as an ordinary project's

    private func fileJSON(_ id: String = "f1", name: String = "Note.md", size: Int = 3,
                          extra: [String: Any] = [:]) -> [String: Any] {
        var file: [String: Any] = ["file_id": id, "name": name, "mime": "text/markdown", "size": size,
                                   "kind": "document", "source": "upload", "created_at": "2026-12-28T10:00:00+00:00"]
        file.merge(extra) { _, new in new }
        return file
    }

    private func takesUploads(as file: [String: Any]) {
        var received = 0
        fake.answers["private.file.begin"] = { _ in
            received = 0
            return ["upload_id": "u1", "chunk_size": 1024]
        }
        fake.answers["private.file.chunk"] = { sent in
            received += Data(base64Encoded: sent["data"] as? String ?? "")?.count ?? 0
            return ["upload_id": "u1", "received": received]
        }
        fake.answers["private.file.end"] = { _ in ["file": file] }
    }

    func testWritingOverAFileKeepsItsIdAndItsPlace() async throws {
        try await unlockAndLoad()
        let project = projectJSON()
        let old = fileJSON()
        fake.answers["private.project.get"] = { _ in ["project": project, "chats": [], "files": [old]] }
        try await client.openProject(projectId)
        let files = client.project(projectId)?.files
        takesUploads(as: fileJSON(size: 7, extra: ["updated_at": "2026-12-29T10:00:00+00:00"]))
        try await client.upload(Data("changed".utf8), name: "Note.md", toProject: projectId, replacing: "f1")
        XCTAssertEqual(fake.last("private.file.begin")?["replaces"] as? String, "f1")
        XCTAssertEqual(client.projectFiles[projectId]?.map(\.file_id), ["f1"])
        XCTAssertEqual(client.projectFiles[projectId]?.first?.size, 7)
        XCTAssertEqual(client.project(projectId)?.files, files, "no new file")

        takesUploads(as: fileJSON("f2"))
        try await client.upload(Data("new".utf8), name: "Note.md", toProject: projectId)
        XCTAssertNil(fake.last("private.file.begin")?["replaces"])
    }

    func testAFileChangedElsewhereIsReadAgain() async throws {
        try await unlockAndLoad()
        let project = projectJSON()
        var made = fileJSON(extra: ["source": "agent", "made_by": "harbor"])
        fake.answers["private.project.get"] = { _ in ["project": project, "chats": [], "files": [made]] }
        var words = "one"
        fake.answers["private.file.read"] = { _ in
            ["offset": 0, "data": Data(words.utf8).base64EncodedString(), "done": true]
        }
        try await client.openProject(projectId)
        let file = try XCTUnwrap(client.projectFiles[projectId]?.first)
        XCTAssertEqual(file.made_by, "harbor")
        XCTAssertFalse(file.isEditableText, "an agent's file isn't yours to edit")
        let first = try await client.data(for: file)
        XCTAssertEqual(first, Data("one".utf8))

        words = "two"
        made["updated_at"] = "2026-12-29T10:00:00+00:00"
        try await client.openProject(projectId)
        let again = try await client.data(for: file)
        XCTAssertEqual(again, Data("two".utf8))

        XCTAssertTrue(PrivateFile(file_id: "a", name: "a.md", size: 3).isEditableText)
        XCTAssertFalse(PrivateFile(file_id: "b", name: "b.md", size: 3, source: "chat_copy").isEditableText)
        XCTAssertFalse(PrivateFile(file_id: "c", name: "c.pdf", mime: "application/pdf", size: 3).isEditableText)
    }

    func testAFileSentInAChatIsOnlyReadFromTheProject() async throws {
        try await unlockAndLoad()
        let project = projectJSON()
        let sent = fileJSON("s1", extra: ["added": false])
        let mine = fileJSON("f1")
        fake.answers["private.project.get"] = { _ in ["project": project, "chats": [], "files": [sent, mine]] }
        try await client.openProject(projectId)
        let files = try XCTUnwrap(client.projectFiles[projectId])
        XCTAssertEqual(files.map(\.isFromChat), [true, false])
        XCTAssertEqual(files.map(\.isEditableText), [false, true])
    }

    /// A photo in Private never says where or when it was taken, or on what; it keeps the right way up.
    func testPrivatePhotosLoseTheirLocation() throws {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 20), format: format).image { context in
            UIColor.red.setFill(); context.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        }
        for type in [UTType.jpeg, .png, .heic, .tiff] {
            let photo = NSMutableData()
            let writer = try XCTUnwrap(CGImageDestinationCreateWithData(photo, type.identifier as CFString, 1, nil), type.identifier)
            let facts: [CFString: Any] = [
                kCGImagePropertyOrientation: 6,
                kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 12.5, kCGImagePropertyGPSLatitudeRef: "N",
                                                kCGImagePropertyGPSLongitude: 45.5, kCGImagePropertyGPSLongitudeRef: "E"],
                kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "Test Camera"],
                kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2020:01:02 03:04:05"]]
            CGImageDestinationAddImage(writer, try XCTUnwrap(image.cgImage), facts as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(writer))
            XCTAssertTrue(PrivatePicked.hasDetails(photo as Data), "\(type) starts with details")

            let picked = try PrivatePicked.make(photo as Data, name: "Photo.\(type.preferredFilenameExtension ?? "")", type: type)
            XCTAssertFalse(PrivatePicked.hasDetails(picked.data), "\(type) still has details")
            for word in ["Test Camera", "2020:01:02", "2020-01-02"] {
                XCTAssertNil(picked.data.range(of: Data(word.utf8)), "\(type) still says \(word)")
            }
            let shown = try XCTUnwrap(UIImage(data: picked.data))
            let before = try XCTUnwrap(UIImage(data: photo as Data))
            if type == .jpeg { XCTAssertEqual(before.size, CGSize(width: 20, height: 40)) }   // turned, as phones save them
            XCTAssertEqual(shown.size, before.size, "\(type) is as it was")
            XCTAssertEqual(UTType(filenameExtension: (picked.name as NSString).pathExtension)?.preferredMIMEType, picked.mime)
        }
        let words = Data("hello".utf8)
        XCTAssertEqual(try PrivatePicked.make(words, name: "a.txt", type: .plainText).data, words)
    }

    func testFilesGoUpOneByOneAndAFailureStaysUntilLocked() async throws {
        try await unlockAndLoad()
        let project = projectJSON()
        fake.answers["private.project.get"] = { _ in ["project": project, "chats": [], "files": []] }
        try await client.openProject(projectId)
        fake.answers["private.file.begin"] = { _ in
            throw PrivateError(code: "PRIVATE_UNAVAILABLE", reason: "Not now.")
        }
        let picked = PrivatePicked(name: "a.txt", mime: "text/plain", data: Data("a".utf8))
        client.uploads.add([.picked(picked)], to: projectId)
        var done = await waitUntil { self.client.uploads.failures(in: self.projectId) == 1 }
        XCTAssertTrue(done)
        let row = try XCTUnwrap(client.uploads.rows(in: projectId).first)
        XCTAssertEqual(row.stage, .failed("Not now."))
        XCTAssertTrue(client.uploads.canRetry(row))

        takesUploads(as: fileJSON(name: "a.txt", size: 1))
        client.uploads.retry(row)
        done = await waitUntil { self.client.uploads.items.isEmpty }
        XCTAssertTrue(done)
        XCTAssertEqual(client.projectFiles[projectId]?.map(\.name), ["a.txt"])

        fake.answers["private.file.begin"] = { _ in throw PrivateError(code: "PRIVATE_UNAVAILABLE", reason: "No.") }
        client.uploads.add([.picked(picked)], to: projectId)
        done = await waitUntil { self.client.uploads.failures(in: self.projectId) == 1 }
        XCTAssertTrue(done)
        client.lock()
        XCTAssertTrue(client.uploads.items.isEmpty, "names go with the lock")
    }

    func testCopyInThePrivateEditorStaysHereAndNothingElseLeavesIt() {
        let board = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: board.name) }
        let box = PrivateTextBox(frame: CGRect(x: 0, y: 0, width: 300, height: 300), textContainer: nil)
        box.board = board
        box.text = "zz secret words"
        box.selectedRange = NSRange(location: 3, length: 6)
        box.copy(nil)
        XCTAssertEqual(board.string, "secret")
        box.cut(nil)
        XCTAssertEqual(box.text, "zz  words")
        for away in ["_share:", "_lookup:", "_translate:", "_define:", "makeTextWritingDirectionRightToLeft:"] {
            XCTAssertFalse(box.canPerformAction(NSSelectorFromString(away), withSender: nil), away)
        }
        XCTAssertEqual(box.autocorrectionType, .no)
        XCTAssertEqual(box.writingToolsBehavior, UIWritingToolsBehavior.none)
        XCTAssertEqual(box.textDragInteraction?.isEnabled, false)
    }

    // MARK: - Lists

    func testDeletingIsNotUndoneByAnOlderList() async throws {
        try await unlockAndLoad()
        let gate = Gate()
        let project = projectJSON()
        let chat = chatJSON()
        fake.answers["private.list"] = { _ in
            await gate.wait()
            return ["projects": [project], "chats": [chat], "capabilities": []]
        }
        let reading = Task { try await client.refresh() }
        await until(gate)
        try await client.delete(chatId)
        gate.open()
        try await reading.value
        XCTAssertTrue(client.chats.isEmpty)

        try await client.deleteProject(projectId)
        XCTAssertTrue(client.projects.isEmpty)
    }

    func testAChangeElsewhereIsReadAgain() async throws {
        try await unlockAndLoad()
        let renamed = projectJSON("New name")
        fake.answers["private.list"] = { _ in ["projects": [renamed], "chats": [], "capabilities": ["talk"]] }
        client.receive(FakePrivateTransport.push("private.changed", ["what": "projects", "project_id": projectId]))
        await client.refreshing?.value
        XCTAssertEqual(client.projects.map(\.name), ["New name"])
        XCTAssertTrue(client.chats.isEmpty)
    }

    func testCreateRenameAndCopyAChat() async throws {
        try await unlockAndLoad()
        let id = "pp_" + String(repeating: "c", count: 32)
        let made = projectJSON("Trip", id: id, chats: 0)
        fake.answers["private.project.create"] = { _ in ["project": made] }
        try await client.createProject(name: "Trip")
        XCTAssertNil(fake.last("private.project.create")?["goal"])
        XCTAssertEqual(client.projects.first?.name, "Trip")

        fake.answers["private.project.chat.copy"] = { _ in
            ["file": ["file_id": "f3", "name": "Old chat", "mime": "text/markdown", "size": 3, "kind": "document",
                      "source": "chat_copy", "created_at": "2026-12-28T10:00:00+00:00"]]
        }
        let file = try await client.copyChat(sessionId: "s1", of: "harbor", into: id)
        XCTAssertTrue(file.isChatCopy)
        XCTAssertEqual(client.projectFiles[id]?.count, 1)

        fake.answers["private.rename"] = { [self] _ in ["chat_id": chatId, "title": "Rings"] }
        try await client.rename(chatId, to: "Rings")
        XCTAssertEqual(client.chat(chatId)?.title, "Rings")
    }

    func testAProjectHasAnEmojiAsAnOrdinaryOne() async throws {
        try await unlockAndLoad()
        XCTAssertEqual(client.projects.first?.icon, ProjectText.defaultIcon, "an older plugin keeps none")

        var made = projectJSON("Trip", id: "pp_" + String(repeating: "c", count: 32), chats: 0)
        made["icon"] = "🏝"
        let answer = made
        fake.answers["private.project.create"] = { _ in ["project": answer] }
        let project = try await client.createProject(name: "Trip", icon: "🏝")
        XCTAssertEqual(fake.last("private.project.create")?["icon"] as? String, "🏝")
        XCTAssertEqual(project.icon, "🏝")

        fake.answers["private.project.update"] = { _ in ["project": answer] }
        try await client.updateProject(project.project_id, icon: "🏝")
        XCTAssertEqual(fake.last("private.project.update")?["icon"] as? String, "🏝")
    }

    func testAProjectsStatusLineSaysWhatIsHappening() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let project = PrivateProject(project_id: projectId, name: "Trip", updated_at: "2026-12-28T10:00:00+00:00",
                                     chats: 2, files: 1)
        var one = PrivateChat(chat_id: chatId, profile_id: "harbor", project_id: projectId)
        var two = PrivateChat(chat_id: "quill.p-" + String(repeating: "d", count: 32), profile_id: "quill",
                              project_id: projectId)
        func status(_ jobs: Set<String> = []) -> PrivateProjectStatus {
            PrivateProjectStatus(project, chats: [one, two], jobs: jobs, name: { $0.capitalized }, now: now)
        }
        XCTAssertTrue(status().line.hasPrefix("2 chats · 1 file · "))
        XCTAssertFalse(status().needsYou)
        XCTAssertEqual(status([two.chat_id]).line, "Quill is running a job")
        one.working = true
        XCTAssertEqual(status().line, "Harbor is working")
        XCTAssertEqual(status([two.chat_id]).line, "2 working")
        two.waiting = 1
        two.waiting_until = now.timeIntervalSince1970 + 60
        XCTAssertEqual(status().line, "1 needs you")
        XCTAssertTrue(status().needsYou)
        two.waiting_until = now.timeIntervalSince1970 - 1
        XCTAssertEqual(status().line, "Harbor is working", "a card that ran out waits for nothing")
        let empty = PrivateProject(project_id: projectId, name: "New")
        XCTAssertEqual(PrivateProjectStatus(empty, chats: [], name: { $0 }).line, "No chats yet")
    }

    func testACardMakesTheListsSayWhatIsWaiting() async throws {
        try await unlockAndLoad()
        var chat = chatJSON()
        chat["waiting"] = 1
        chat["waiting_until"] = 4_000_000_000.0
        let waiting = chat
        let project = projectJSON()
        fake.answers["private.list"] = { _ in ["projects": [project], "chats": [waiting], "capabilities": []] }
        client.receive(FakePrivateTransport.push("private.call.changed",
                                                 ["chat_id": chatId, "card_id": "c1", "state": "replaced"]))
        await client.refreshing?.value
        XCTAssertEqual(client.chat(chatId)?.waiting(at: .now), 1)
    }

    // MARK: - Nothing kept

    func testNothingPrivateReachesThePhonesStorageOrLogs() async throws {
        let word = "zzsecretword7c1f"
        let project = projectJSON(word)
        let chat = chatJSON(title: word)
        fake.answers["private.list"] = { _ in ["projects": [project], "chats": [chat], "capabilities": []] }
        try await unlockAndLoad()
        let page = history([message(1, "user", word)])
        fake.answers["private.history"] = { _ in page }
        try await client.open(chatId)
        fake.answers["private.file.begin"] = { _ in ["upload_id": "u1", "chunk_size": 1024] }
        fake.answers["private.file.chunk"] = { _ in ["upload_id": "u1", "received": word.utf8.count] }
        fake.answers["private.file.end"] = { _ in ["file": ["file_id": "f1", "name": word]] }
        _ = try await client.upload(Data(word.utf8), name: word, toChat: chatId)
        client.receive(FakePrivateTransport.push("private.draft", ["chat_id": chatId, "draft_id": "d", "text": word]))

        var printed = ""
        dump(client.projects, to: &printed)
        dump(client.threads, to: &printed)
        printed += "\(client.chats) \(String(reflecting: client.thread(chatId)))"
        XCTAssertFalse(printed.contains(word))

        XCTAssertFalse("\(UserDefaults.standard.dictionaryRepresentation())".contains(word))
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let files = FileManager.default.enumerator(at: home, includingPropertiesForKeys: [.isRegularFileKey])
        while let url = files?.nextObject() as? URL {
            XCTAssertFalse(url.lastPathComponent.contains(word), url.path)
            if let data = try? Data(contentsOf: url) {
                XCTAssertNil(data.range(of: Data(word.utf8)), url.path)
            }
        }
    }

    // MARK: - This iPhone's key

    private func sentKey(_ type: String) -> String? { fake.last(type)?["phone_key"] as? String }

    func testTheFirstPinMakesAKeyAndEveryPinRequestSendsIt() async throws {
        let store = InMemoryPrivatePhoneKeys()
        fake.phoneKeys = store
        try await client.setPin("123456")
        let key = try XCTUnwrap(store.keys["ins_fake"])
        XCTAssertEqual(Data(base64Encoded: key)?.count, 32)
        XCTAssertEqual(sentKey("private.pin.set"), key)
        try await client.unlock("123456")
        XCTAssertEqual(sentKey("private.unlock"), key)
        try await client.changePin(from: "123456", to: "654321")
        XCTAssertEqual(sentKey("private.pin.change"), key)
        // Each instance has its own; one that's there already is used as it is.
        fake.instanceId = "ins_other"
        try await client.setPin("123456")
        XCTAssertNotEqual(store.keys["ins_other"], key)
        fake.instanceId = "ins_fake"
        try await client.setPin("123456")
        XCTAssertEqual(store.keys["ins_fake"], key)
    }

    func testAResetReplacesTheKeyOnlyOnceTheInstanceHasTakenIt() async throws {
        let store = InMemoryPrivatePhoneKeys(["ins_fake": "old"])
        fake.phoneKeys = store
        fake.answers["private.pin.reset"] = { _ in throw PrivateError(code: "NOT_ALLOWED", reason: "No.") }
        await assertThrows("NOT_ALLOWED") { try await client.resetPinErasingEverything(to: "654321") }
        XCTAssertEqual(store.keys["ins_fake"], "old")
        let sent = try XCTUnwrap(sentKey("private.pin.reset"))
        XCTAssertNotEqual(sent, "old")
        XCTAssertEqual(store.pendingKeys["ins_fake"], sent)
        fake.answers["private.pin.reset"] = nil
        try await client.resetPinErasingEverything(to: "654321")
        XCTAssertEqual(sentKey("private.pin.reset"), sent, "the instance may already have it")
        XCTAssertEqual(store.keys["ins_fake"], sent)
        XCTAssertNil(store.pendingKeys["ins_fake"])
    }

    func testTheFirstKeyIsPendingUntilTakenSoALostReplyLosesNothing() async throws {
        let store = InMemoryPrivatePhoneKeys()
        fake.phoneKeys = store
        fake.answers["private.pin.set"] = { _ in throw PrivateError(code: "TIMEOUT", reason: "No answer.") }
        await assertThrows("TIMEOUT") { try await client.setPin("123456") }
        let sent = try XCTUnwrap(sentKey("private.pin.set"))
        XCTAssertNil(store.keys["ins_fake"], "nothing goes to iCloud before the instance has it")
        XCTAssertEqual(store.pendingKeys["ins_fake"], sent)
        // Asked again, or refused because the first did arrive: the same key, and it stays.
        fake.answers["private.pin.set"] = { _ in throw PrivateError(code: "PRIVATE_PIN_ALREADY_SET", reason: "Set.") }
        await assertThrows("PRIVATE_PIN_ALREADY_SET") { try await client.setPin("123456") }
        XCTAssertEqual(sentKey("private.pin.set"), sent)
        XCTAssertEqual(store.pendingKeys["ins_fake"], sent)
        // The instance does have it: unlocking finds it and moves it to iCloud.
        try await client.unlock("123456")
        XCTAssertEqual(sentKey("private.unlock"), sent)
        XCTAssertEqual(store.keys["ins_fake"], sent)
        XCTAssertNil(store.pendingKeys["ins_fake"])
    }

    /// A reset whose reply never came: iCloud still has the old key.
    func testARefusedKeyIsFollowedByThePendingOne() async throws {
        let store = InMemoryPrivatePhoneKeys(["ins_fake": "old"], pending: ["ins_fake": "new"])
        fake.phoneKeys = store
        fake.answers["private.pin.change"] = { sent in
            if sent["phone_key"] as? String == "old" { throw PrivateError.noPhoneKey }
            return [:]
        }
        try await client.changePin(from: "123456", to: "654321")
        XCTAssertEqual(fake.requests.compactMap { $0.data["phone_key"] as? String }, ["old", "new"])
        XCTAssertTrue(client.unlocked)
        XCTAssertEqual(store.keys["ins_fake"], "new")
        XCTAssertNil(store.pendingKeys["ins_fake"])
    }

    /// Two iPhones set up at once: the key that came through iCloud is the real one, and this one's is dropped.
    func testAnotherIPhonesKeyIsNeverWrittenOver() async throws {
        let store = InMemoryPrivatePhoneKeys(["ins_fake": "theirs"], pending: ["ins_fake": "mine"])
        fake.phoneKeys = store
        fake.answers["private.unlock"] = { _ in
            throw PrivateError(code: "PIN_WRONG", reason: "Wrong PIN.", triesLeft: 4)
        }
        await assertThrows("PIN_WRONG") { try await client.unlock("000000") }
        XCTAssertEqual(fake.types, ["private.unlock"], "a wrong PIN is tried once")
        XCTAssertEqual(store.pendingKeys["ins_fake"], "mine")
        fake.answers["private.unlock"] = nil
        try await client.unlock("123456")
        XCTAssertEqual(sentKey("private.unlock"), "theirs")
        XCTAssertEqual(store.keys["ins_fake"], "theirs")
        XCTAssertNil(store.pendingKeys["ins_fake"])
    }

    func testWhenNoKeyIsTakenBothStayAsTheyAre() async throws {
        let store = InMemoryPrivatePhoneKeys(["ins_fake": "old"], pending: ["ins_fake": "new"])
        fake.phoneKeys = store
        fake.answers["private.unlock"] = { _ in throw PrivateError.noPhoneKey }
        let outcome = await client.pinAnswer { try await self.client.unlock("123456") }
        XCTAssertEqual(outcome, .noKey(PrivateError.noPhoneKey.reason))
        XCTAssertEqual(fake.types.count, 2)
        XCTAssertEqual(store.keys["ins_fake"], "old")
        XCTAssertEqual(store.pendingKeys["ins_fake"], "new")
    }

    func testLockingBetweenTheTwoKeysSendsNothingMore() async throws {
        fake.phoneKeys = InMemoryPrivatePhoneKeys(["ins_fake": "old"], pending: ["ins_fake": "new"])
        fake.answers["private.unlock"] = { _ in
            self.client.lock()
            throw PrivateError.noPhoneKey
        }
        await assertThrows("PRIVATE_LOCKED") { try await client.unlock("123456") }
        XCTAssertEqual(fake.types.filter { $0 == "private.unlock" }.count, 1)
        XCTAssertFalse(client.unlocked)
    }

    func testAKeychainThatFailsNeverLosesAKey() async throws {
        let store = FailingKeys()
        fake.phoneKeys = store
        // Can't be kept: nothing is sent.
        store.failing = [.savePending]
        let unsaved = await client.pinAnswer { try await self.client.setPin("123456") }
        XCTAssertEqual(unsaved, .failed(PrivateError.phoneKeyNotSaved.reason))
        XCTAssertEqual(fake.types, [])
        // Can't be moved to iCloud: it stays pending, and still opens.
        store.failing = [.save]
        try await client.setPin("123456")
        let sent = try XCTUnwrap(sentKey("private.pin.set"))
        XCTAssertTrue(client.unlocked)
        XCTAssertEqual(store.inner.pendingKeys["ins_fake"], sent)
        store.failing = []
        try await client.unlock("123456")
        XCTAssertEqual(store.inner.keys["ins_fake"], sent)
        XCTAssertNil(store.inner.pendingKeys["ins_fake"])
        // Can't be read: that isn't "there is none".
        store.failing = [.read]
        let unread = await client.pinAnswer { try await self.client.setPin("123456") }
        XCTAssertEqual(unread, .failed(PrivateError.phoneKeyUnreadable.reason))
        XCTAssertEqual(store.inner.keys["ins_fake"], sent)
    }

    private final class FailingKeys: PrivatePhoneKeyStore {
        enum Step { case read, save, savePending }
        let inner = InMemoryPrivatePhoneKeys()
        var failing: Set<Step> = []

        private func check(_ step: Step) throws {
            if failing.contains(step) { throw KeychainError.invalidData }
        }

        func key(for instanceId: String) throws -> String? { try check(.read); return try inner.key(for: instanceId) }
        func save(_ key: String, for instanceId: String) throws { try check(.save); try inner.save(key, for: instanceId) }
        func pending(for instanceId: String) throws -> String? { try inner.pending(for: instanceId) }
        func savePending(_ key: String?, for instanceId: String) throws {
            try check(.savePending)
            try inner.savePending(key, for: instanceId)
        }
    }

    func testWithoutTheKeyNothingIsSentAndItSaysWhy() async throws {
        fake.phoneKeys = InMemoryPrivatePhoneKeys()
        let words = "This iPhone doesn’t have the key for your private chats. Turn on iCloud Keychain, or use the iPhone that made them."
        let outcome = await client.pinAnswer { try await self.client.unlock("123456") }
        XCTAssertEqual(outcome, .noKey(words))
        await assertThrows("PRIVATE_PHONE_KEY") { try await client.changePin(from: "123456", to: "654321") }
        XCTAssertEqual(fake.types, [])
        XCTAssertFalse(client.unlocked)
    }

    func testAKeyTheInstanceRefusesIsSaidInItsWords() async {
        fake.answers["private.unlock"] = { _ in
            throw PrivateError(code: "PRIVATE_PHONE_KEY", reason: "That key isn’t the one.")
        }
        let outcome = await client.pinAnswer { try await self.client.unlock("123456") }
        XCTAssertEqual(outcome, .noKey("That key isn’t the one."))
        XCTAssertFalse(client.unlocked)
    }

    /// Without the key there is one way back, and the PIN screen says it.
    func testThePinScreenSaysTheWayBackWithoutTheKey() {
        var entry = PrivatePinEntry(.enter)
        for digit in 1...6 { entry.type(digit) }
        XCTAssertFalse(entry.answered(.unlock("123456"), .noKey("No key.")))
        XCTAssertEqual(entry.message, "No key.")
        XCTAssertEqual(entry.digits, "")
        let words = PrivatePinScreen.wayBack(choosing: false, noKey: true)
        XCTAssertTrue(words.contains("new code"))
        XCTAssertTrue(words.contains("Start Over"))
        XCTAssertTrue(words.contains("erases every private project"))
        XCTAssertTrue(PrivatePinScreen.keyLine.contains("With iCloud Keychain off, it’s only on this iPhone."))
    }

    // MARK: - Deleted agents and "locked"

    func testAChatWhoseAgentWasDeletedSaysSo() async throws {
        var chat = chatJSON()
        chat["agent_deleted"] = true
        let listed = chat
        fake.answers["private.list"] = { _ in ["projects": [], "chats": [listed], "capabilities": []] }
        try await unlockAndLoad()
        XCTAssertTrue(client.agentDeleted(chatId))

        let other = "harbor.p-" + String(repeating: "c", count: 32)
        fake.answers["private.history"] = { _ in
            ["chat_id": other, "messages": [], "more": false, "working": false,
             "agent_deleted": true]
        }
        XCTAssertFalse(client.agentDeleted(other))
        try await client.open(other)
        XCTAssertTrue(client.agentDeleted(other), "the history says it too")
    }

    func testAnyRequestAnsweredWithLockedLocksThePhone() async throws {
        fake.answers["private.call.list"] = { _ in throw PrivateError.locked }
        fake.answers["private.rename"] = { _ in throw PrivateError.locked }
        try await unlockAndLoad()
        await client.calls.load(chatId)
        XCTAssertFalse(client.unlocked, "the calls model's requests too")
        XCTAssertTrue(client.chats.isEmpty)

        try await unlockAndLoad()
        await assertThrows("PRIVATE_LOCKED") { try await client.rename(chatId, to: "New") }
        XCTAssertFalse(client.unlocked)
    }

    #if os(iOS)
    func testLeavingLekoraLocksWithNoScreenToDoIt() async throws {
        let center = NotificationCenter()
        client = PrivateClient(transport: fake, center: center)
        try await unlockAndLoad()
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertFalse(client.unlocked)
        XCTAssertTrue(client.chats.isEmpty)
        while !fake.types.contains("private.lock") { await Task.yield() }
    }
    #endif
}
