import XCTest
@testable import Lekora

/// Restarting Hermes from the app (docs/restart.md): what's asked, and how the app knows it's back.
@MainActor
final class HermesRestartTests: XCTestCase {
    private var host: FakeHost!
    private var directory: URL!

    override func setUp() async throws {
        host = try FakeHost()
        host.profiles = [["profile_id": "default", "name": "Lauren", "avatar": "sparkles"]]
        host.history = [(1, "assistant", "Hi", "default")]
        host.restartBoot = "first"
        try await host.start()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("restart-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        host.stop()
        host = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func connected() async throws -> GatewayClient {
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default"], activeProfileId: "default").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false, cacheStore: ChatCacheStore(directory: directory))
        await gateway.resumeSavedSession()
        _ = await waitUntil { !gateway.timeline.entries.isEmpty }
        return gateway
    }

    /// Hermes goes away and another run of it takes the phone back.
    private func restarted(_ gateway: GatewayClient, as boot: String) async {
        host.restartBoot = boot
        host.restartPending = false
        host.dropConnections()
        _ = await waitUntil { gateway.state == .disconnected }
        await gateway.resumeSavedSession()
        _ = await waitUntil { gateway.hermesBoot == boot }
    }

    func testThereIsARestartOnlyWhereHermesSaysSo() async throws {
        let with = try await connected()
        XCTAssertEqual(with.hermesBoot, "first")
        XCTAssertNil(with.restartingFrom)
        host.restartBoot = nil
        let without = try await connected()
        XCTAssertNil(without.hermesBoot, "an older plugin")
        without.restartWanted = true
        XCTAssertFalse(without.takeRestartQuestion())
    }

    func testItIsBackWhenAnotherRunSaysHello() async throws {
        host.restartBusy = 2
        host.restartBackground = 1
        let gateway = try await connected()
        let status = await gateway.restartStatus()
        XCTAssertEqual(status?.busy, 2)
        XCTAssertEqual(status?.background, 1)

        try await gateway.restartHermes()
        XCTAssertEqual(gateway.restartingFrom, "first")
        let asked = host.received(type: "hermes.restart").map { ($0["data"] as? [String: Any])?["boot"] as? String }
        XCTAssertEqual(asked, ["first"])
        try await gateway.restartHermes()
        XCTAssertEqual(host.received(type: "hermes.restart").count, 1, "once")

        // The same run again, the restart still waiting: not back.
        host.dropConnections()
        _ = await waitUntil { gateway.state == .disconnected }
        await gateway.resumeSavedSession()
        _ = await waitUntil { gateway.isOnline }
        XCTAssertEqual(gateway.restartingFrom, "first")

        await restarted(gateway, as: "second")
        XCTAssertNil(gateway.restartingFrom)
        XCTAssertFalse(gateway.restartOverdue)
    }

    /// What each `hermes.restart` asked about waiting.
    private var askedNow: [Bool] {
        host.received(type: "hermes.restart").map { ($0["data"] as? [String: Any])?["now"] as? Bool ?? false }
    }

    func testAWaitCanBeStopped() async throws {
        host.restartBusy = 1
        let gateway = try await connected()
        try await gateway.restartHermes()
        XCTAssertTrue(gateway.restartWaiting)
        try await gateway.restartHermes()
        XCTAssertEqual(askedNow, [false], "still waiting: nothing more to ask")

        try await gateway.restartHermes(now: true)
        XCTAssertFalse(gateway.restartWaiting)
        XCTAssertEqual(askedNow, [false, true])
        try await gateway.restartHermes(now: true)
        XCTAssertEqual(askedNow.count, 2, "once")
    }

    func testRestartNowDoesNotWait() async throws {
        host.restartBusy = 1
        let gateway = try await connected()
        try await gateway.restartHermes(now: true)
        XCTAssertFalse(gateway.restartWaiting)
        XCTAssertEqual(askedNow, [true])
    }

    func testARefusedRestartNowLeavesTheWaitAsItWas() async throws {
        host.restartBusy = 1
        let gateway = try await connected()
        try await gateway.restartHermes()
        host.restartRefusal = "RESTART_FAILED"
        do {
            try await gateway.restartHermes(now: true)
            XCTFail("refused")
        } catch {}
        XCTAssertTrue(gateway.restartWaiting)
        XCTAssertEqual(gateway.restartingFrom, "first")
    }

    func testGoneTooLongSaysToCheckTheComputer() async throws {
        let gateway = try await connected()
        gateway.restartPatience = 0.2
        try await gateway.restartHermes()
        // Connected and waiting for its agents: not overdue, however long.
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertFalse(gateway.restartOverdue)

        host.dropConnections()
        let overdue = await waitUntil { gateway.restartOverdue }
        XCTAssertTrue(overdue)
        await restarted(gateway, as: "second")
        XCTAssertFalse(gateway.restartOverdue)
        XCTAssertNil(gateway.restartingFrom)
    }

    func testARefusalEndsIt() async throws {
        let gateway = try await connected()
        host.restartRefusal = "HERMES_STOPPING"
        do {
            try await gateway.restartHermes()
            XCTFail("refused")
        } catch {
            XCTAssertEqual(RestartWords.problem(error), "Hermes is already shutting down.")
        }
        XCTAssertNil(gateway.restartingFrom)
    }

    func testTheQuestionAfterKeysIsAskedOnce() async throws {
        let gateway = try await connected()
        XCTAssertFalse(gateway.takeRestartQuestion(), "nothing waits")
        gateway.restartWanted = true
        XCTAssertTrue(gateway.takeRestartQuestion())
        XCTAssertFalse(gateway.takeRestartQuestion(), "not twice")

        gateway.restartWanted = true
        await restarted(gateway, as: "second")
        XCTAssertFalse(gateway.takeRestartQuestion(), "it has restarted since")
    }

    func testAKeyThatNeedsARestartIsRemembered() async throws {
        host.hasKeys = true
        host.keysListed = [.init(name: "OPENROUTER_API_KEY", label: "OpenRouter", group: "models")]
        let gateway = try await connected()
        let keys = KeysModel(gateway: gateway, authenticator: OpensAtOnce())
        await keys.unlock()
        await keys.load()

        try await keys.save("OPENROUTER_API_KEY", value: "not-a-real-key-3333", for: ["default"])
        XCTAssertFalse(gateway.restartWanted, "this one works as it is")

        host.keysRestart = ["default"]
        try await keys.save("OPENROUTER_API_KEY", value: "not-a-real-key-4444", for: ["default"])
        XCTAssertTrue(gateway.restartWanted)

        await restarted(gateway, as: "second")
        let cleared = await waitUntil { keys.reports["OPENROUTER_API_KEY"]?.restart.isEmpty == true }
        XCTAssertTrue(cleared, "nothing waits any more")
    }

    func testTheQuestionShowsWhatsRunning() {
        XCTAssertEqual(RestartWords.running(busy: 2, background: 1), "2 agents working · 1 background task")
        XCTAssertEqual(RestartWords.running(busy: 1, background: 0), "1 agent working")
        XCTAssertEqual(RestartWords.running(busy: 0, background: 3), "3 background tasks")
        XCTAssertNil(RestartWords.running(busy: 0, background: 0))

        let idle = HermesRestartReply(restarting: false, busy: 0, background: 0)
        XCTAssertTrue(RestartWords.isIdle(idle), "just Restart Now")
        XCTAssertFalse(RestartWords.isIdle(nil), "not known")
        XCTAssertTrue(RestartWords.canWait(nil), "so you can still wait")
        let onlyBackground = HermesRestartReply(restarting: false, busy: 0, background: 1)
        XCTAssertFalse(RestartWords.isIdle(onlyBackground))
        XCTAssertFalse(RestartWords.canWait(onlyBackground), "Hermes doesn't wait for background tasks")
        XCTAssertFalse(RestartWords.meaning(idle).contains("cuts off"))
        let busy = RestartWords.meaning(.init(restarting: false, busy: 2, background: 1))
        XCTAssertTrue(busy.hasPrefix("2 agents working · 1 background task"))
        XCTAssertTrue(busy.contains("carry on afterwards. Background tasks are stopped either way."))
        for words in [busy, RestartWords.meaning(idle), RestartWords.meaning(onlyBackground), RestartWords.meaning(nil)] {
            XCTAssertTrue(words.hasSuffix("need sending again."))
        }
    }
}

private final class OpensAtOnce: VaultAuthenticating {
    func unlock(reason: String) async -> VaultUnlock { .unlocked }
    func cancel() {}
}
