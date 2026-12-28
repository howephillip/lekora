import XCTest
@testable import Lekora

/// Backup models (docs/backup-models.md, protocol.md §32) against the fake host.
@MainActor
final class BackupModelsTests: XCTestCase {
    private func connected(_ setUp: (FakeHost) -> Void = { _ in }) async throws -> (FakeHost, GatewayClient) {
        let host = try FakeHost()
        host.profiles = [["profile_id": "assistant", "name": "Assistant", "avatar": "sparkles"],
                         ["profile_id": "helper", "name": "Helper", "avatar": "sparkles"]]
        setUp(host)
        try await host.start()
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["assistant", "helper"], activeProfileId: "assistant").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.resumeSavedSession()
        return (host, gateway)
    }

    private let two = [(provider: "openrouter", model: "maker/first"), (provider: "openrouter", model: "other/second")]

    private func sent(_ host: FakeHost) throws -> (backups: [[String: String]], all: Bool) {
        let data = try XCTUnwrap(host.received(type: "models.backups.set").last?["data"] as? [String: Any])
        return (try XCTUnwrap(data["backups"] as? [[String: String]]), try XCTUnwrap(data["all"] as? Bool))
    }

    func testGet() async throws {
        let (host, gateway) = try await connected { $0.saveBackups(two, for: "assistant") }
        defer { host.stop() }
        let answer = try await gateway.backupModels(for: "assistant")
        XCTAssertEqual(answer.main?.model, "maker/main-model")
        XCTAssertEqual(answer.backups.map(\.model), ["maker/first", "other/second"])
        XCTAssertEqual(answer.agents, 2)
        XCTAssertFalse(answer.same_for_all)
        XCTAssertNil(answer.failed)
        XCTAssertEqual(host.received(type: "models.backups.get").last?["profile_id"] as? String, "assistant")

        host.backupMain = nil
        let none = try await gateway.backupModels(for: "helper")
        XCTAssertNil(none.main)
        XCTAssertEqual(none.backups, [])
    }

    func testAddReorderRemoveAndSave() async throws {
        let (host, gateway) = try await connected { $0.saveBackups(two, for: "assistant") }
        defer { host.stop() }
        var draft = BackupDraft(try await gateway.backupModels(for: "assistant"))
        XCTAssertFalse(draft.changed, "leaving now changes nothing")
        XCTAssertTrue(draft.offersAll)
        XCTAssertFalse(draft.all)
        let refs = draft.saved.backups.map(\.ref)

        draft.add("maker/third", "aimlapi")
        XCTAssertTrue(draft.changed)
        draft.move(from: IndexSet(integer: 2), to: 0)
        XCTAssertEqual(draft.rows.map(\.model), ["maker/third", "maker/first", "other/second"])
        draft.remove(draft.rows[1].id)
        XCTAssertEqual(draft.entries, [BackupEntry(provider: "aimlapi", model: "maker/third"), BackupEntry(ref: refs[1])])

        let reply = try await gateway.setBackupModels(draft.entries, all: draft.sendsAll, for: "assistant")
        let request = try sent(host)
        XCTAssertEqual(request.backups, [["provider": "aimlapi", "model": "maker/third"], ["ref": refs[1]]],
                       "a kept entry goes by its ref alone, a new one by provider and model")
        XCTAssertFalse(request.all)
        XCTAssertEqual(reply.backups.map(\.model), ["maker/third", "other/second"])
        XCTAssertEqual(reply.failed, [])
        XCTAssertNil(host.backupLists["helper"], "only this agent's")
    }

    func testAnEmptyListDoesNotStartCopyingToAllAgents() throws {
        let empty = BackupDraft(BackupModelsData(main: nil, backups: [], same_for_all: true, agents: 3))
        XCTAssertFalse(empty.all)
        XCTAssertFalse(empty.changed)
    }

    func testRemovingAllSendsAnEmptyList() async throws {
        let (host, gateway) = try await connected { $0.saveBackups(two, for: "assistant") }
        defer { host.stop() }
        var draft = BackupDraft(try await gateway.backupModels(for: "assistant"))
        draft.rows.map(\.id).forEach { draft.remove($0) }
        XCTAssertTrue(draft.changed)
        let reply = try await gateway.setBackupModels(draft.entries, all: draft.sendsAll, for: "assistant")
        XCTAssertEqual(try sent(host).backups, [])
        XCTAssertEqual(reply.backups, [])
    }

    func testSameForAllAgents() async throws {
        let (host, gateway) = try await connected {
            $0.saveBackups(two, for: "assistant")
            $0.backupsFail = ["helper"]
        }
        defer { host.stop() }
        var draft = BackupDraft(try await gateway.backupModels(for: "assistant"))
        draft.all = true
        XCTAssertTrue(draft.changed, "copying it is a change, with the list as it was")

        let partly = try await gateway.setBackupModels(draft.entries, all: draft.sendsAll, for: "assistant")
        XCTAssertTrue(try sent(host).all)
        XCTAssertEqual(partly.failed, ["helper"])
        draft.wrote(partly, for: "assistant")
        XCTAssertTrue(draft.all)
        XCTAssertTrue(draft.changed, "there's still something to try again")

        host.backupsFail = []
        let whole = try await gateway.setBackupModels(draft.entries, all: draft.sendsAll, for: "assistant")
        XCTAssertEqual(whole.failed, [])
        XCTAssertTrue(whole.same_for_all)
        XCTAssertEqual(host.backupLists["helper"]?.map { $0["model"] }, ["maker/first", "other/second"])

        // On when every agent has the list; then there's nothing to write until the list changes.
        var after = BackupDraft(try await gateway.backupModels(for: "helper"))
        XCTAssertTrue(after.all)
        XCTAssertFalse(after.changed)
        after.all = false
        XCTAssertFalse(after.changed)
    }

    func testWhatWasChosenStaysWhenThisAgentCouldNotBeWritten() async throws {
        let (host, gateway) = try await connected { $0.backupsFail = ["assistant"] }
        defer { host.stop() }
        var draft = BackupDraft(try await gateway.backupModels(for: "assistant"))
        draft.add("maker/first", "openrouter")
        draft.all = true
        let reply = try await gateway.setBackupModels(draft.entries, all: draft.sendsAll, for: "assistant")
        draft.wrote(reply, for: "assistant")
        XCTAssertEqual(draft.rows.map(\.model), ["maker/first"])
        XCTAssertTrue(draft.changed)
    }

    func testChanged() async throws {
        let (host, gateway) = try await connected { $0.saveBackups(two, for: "assistant") }
        defer { host.stop() }
        var draft = BackupDraft(try await gateway.backupModels(for: "assistant"))
        draft.remove(draft.rows[0].id)
        host.saveBackups([(provider: "nous", model: "maker/elsewhere")], for: "assistant")  // changed meanwhile
        do {
            _ = try await gateway.setBackupModels(draft.entries, all: false, for: "assistant")
            XCTFail("a ref that's gone is refused")
        } catch let error as HostError {
            XCTAssertEqual(error.code, "CHANGED")
            XCTAssertFalse(BackupModelsWords.pluginLacksThem(error))
        }
        let again = try await gateway.backupModels(for: "assistant")
        XCTAssertEqual(again.backups.map(\.model), ["maker/elsewhere"])
    }

    func testAnOlderPlugin() async throws {
        let (host, gateway) = try await connected { $0.lacksBackups = true }
        defer { host.stop() }
        do {
            _ = try await gateway.backupModels(for: "assistant")
            XCTFail("an older plugin doesn't know the message")
        } catch {
            XCTAssertTrue(BackupModelsWords.pluginLacksThem(error))
        }
        // Chat Settings goes on as before.
        await gateway.loadSettings(for: "assistant")
        XCTAssertNotNil(gateway.chatSettings["assistant"])
        guard case .connected = gateway.state else { return XCTFail("still connected") }
    }

    func testWhatCanBeAdded() throws {
        let data = try JSONDecoder().decode(BackupModelsData.self, from: Data("""
            {"main": {"provider": "aimlapi", "model": "maker/main"}, "backups": [], "same_for_all": true, "agents": 1}
            """.utf8))
        var draft = BackupDraft(data)
        XCTAssertFalse(draft.offersAll, "one agent: nothing to copy to")
        XCTAssertFalse(draft.sendsAll)
        XCTAssertEqual(draft.taken("maker/main", "aimlapi"), "Main")
        XCTAssertNil(draft.taken("maker/main", "openrouter"), "the same model from another provider")
        draft.add("maker/main", "aimlapi")
        XCTAssertEqual(draft.rows, [])
        draft.add("maker/a", "openrouter")
        draft.add("maker/a", "openrouter")
        XCTAssertEqual(draft.rows.count, 1)
        XCTAssertEqual(draft.taken("maker/a", "openrouter"), "Added")
        (0..<20).forEach { draft.add("maker/m\($0)", "openrouter") }
        XCTAssertEqual(draft.rows.count, BackupDraft.most)
        XCTAssertFalse(draft.canAdd)
        draft.move(draft.rows[0].id, by: -1)
        XCTAssertEqual(draft.rows[0].model, "maker/a")
        draft.move(draft.rows[0].id, by: 1)
        XCTAssertEqual(draft.rows[1].model, "maker/a")
    }

    func testWords() {
        func backup(_ model: String) -> BackupModelsData.Backup { .init(ref: model, provider: "openrouter", model: model) }
        XCTAssertEqual(BackupModelsWords.count(0), "None")
        XCTAssertEqual(BackupModelsWords.count(1), "1 model")
        XCTAssertEqual(BackupModelsWords.count(2), "2 models")
        XCTAssertEqual(BackupModelsWords.count(nil), "Unknown")
        XCTAssertEqual(BackupModelsWords.line([backup("maker/first"), backup("other/second")]),
                       "If the model fails: first, then second")
        XCTAssertEqual(BackupModelsWords.line([]), "If the model fails, the reply does too")
        XCTAssertNil(BackupModelsWords.line(nil))
        XCTAssertEqual(BackupModelsWords.provider("aimlapi"), "AIML API")
        XCTAssertEqual(BackupModelsWords.provider("custom:local"), "Local")
    }
}
