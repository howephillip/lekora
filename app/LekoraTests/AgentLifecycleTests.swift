import XCTest
@testable import Lekora

/// Creating and deleting agents from the phone (docs/agent-lifecycle.md).
@MainActor
final class AgentLifecycleTests: XCTestCase {
    private var host: FakeHost!

    override func setUp() async throws {
        host = try FakeHost()
        host.profiles = [
            ["profile_id": "default", "name": "Default", "avatar": "sparkles"],
            ["profile_id": "bruce", "name": "Bruce", "avatar": "sparkles"],
        ]
        host.history = [
            (1, "user", "hi bruce", "bruce"),
            (2, "assistant", "Bruce here.", "bruce"),
        ]
        try await host.start()
    }

    override func tearDown() async throws {
        host.stop()
        host = nil
    }

    private func connectedGateway(choose: [String]? = ["default", "bruce"],
                                  store: InMemoryCredentialStore = InMemoryCredentialStore()) async -> GatewayClient {
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.pairAndConnect(pairingToken: host.validPairingToken, instanceId: host.instanceId,
                                     candidateEndpoints: [host.endpoint])
        if let choose { gateway.chooseProfiles(choose) }
        return gateway
    }

    private func hostError(_ work: () async throws -> Void) async -> HostError? {
        do {
            try await work()
            return nil
        } catch {
            return error as? HostError
        }
    }

    // MARK: - Naming

    func testNamingMatchesTheHostRule() {
        XCTAssertEqual(ProfileNaming.id(for: "Research Assistant"), "research-assistant")
        XCTAssertEqual(ProfileNaming.id(for: "  Bruce  "), "bruce")
        XCTAssertEqual(ProfileNaming.id(for: "Q3 / Finance!!"), "q3-finance")
        XCTAssertEqual(ProfileNaming.id(for: String(repeating: "a", count: 80)).count, 64)
        XCTAssertEqual(ProfileNaming.id(for: "!!!"), "")
    }

    // MARK: - Create

    func testCreateSendsNameAndDescriptionAndSwitchesToTheNewAgent() async throws {
        let gateway = await connectedGateway()

        let created = try await gateway.createProfile(name: "Research Assistant", description: "  Finds sources ")

        XCTAssertEqual(created.profile_id, "research-assistant")
        let request = try XCTUnwrap(host.received(type: "profile.create").first?["data"] as? [String: Any])
        XCTAssertEqual(request["name"] as? String, "Research Assistant")
        XCTAssertEqual(request["description"] as? String, "Finds sources")
        XCTAssertTrue(gateway.enabledProfiles.contains { $0.profile_id == "research-assistant" })
        XCTAssertEqual(gateway.activeProfileId, "research-assistant")
    }

    func testCreateDuringSetupDoesNotSkipTheChooser() async throws {
        let gateway = await connectedGateway(choose: nil)
        XCTAssertTrue(gateway.needsProfileChoice)

        try await gateway.createProfile(name: "Research")

        XCTAssertTrue(gateway.needsProfileChoice, "the user still finishes Choose Your Agents")
        XCTAssertTrue(gateway.profiles.contains { $0.profile_id == "research" })
    }

    func testCreateErrorsComeBackReadable() async {
        let gateway = await connectedGateway()
        let duplicate = await hostError { try await gateway.createProfile(name: "Bruce") }
        XCTAssertEqual(duplicate?.code, "PROFILE_EXISTS")
        let invalid = await hostError { try await gateway.createProfile(name: "!!!") }
        XCTAssertEqual(invalid?.code, "INVALID_NAME")
        // Still usable afterwards.
        let created = try? await gateway.createProfile(name: "Ok")
        XCTAssertEqual(created?.profile_id, "ok")
    }

    func testDisconnectWhileWaitingFailsTheRequestInsteadOfHanging() async {
        let gateway = await connectedGateway()
        host.ignoreCreates = true
        async let outcome = hostError { try await gateway.createProfile(name: "Slow") }
        _ = await waitUntil { !self.host.received(type: "profile.create").isEmpty }
        gateway.agentCheckWait = 0.5
        gateway.disconnect()
        let error = await outcome
        XCTAssertEqual(error?.code, GatewayClient.agentUnsure, "it may still be made: the phone doesn't call it a failure")
    }

    func testCreateWhenNotConnectedFails() async {
        let gateway = GatewayClient(keychain: InMemoryCredentialStore(), requireTLS: false)
        let error = await hostError { try await gateway.createProfile(name: "x") }
        XCTAssertEqual(error?.code, "DISCONNECTED")
    }

    // MARK: - Delete

    func testDeleteSendsExplicitConfirmationAndRemovesTheAgent() async throws {
        let gateway = await connectedGateway()
        gateway.switchToProfile("bruce")
        _ = await waitUntil { gateway.timeline.entries(for: "bruce").count == 2 }

        let deleted = try await gateway.deleteProfile("bruce")

        let request = try XCTUnwrap(host.received(type: "profile.delete").first?["data"] as? [String: Any])
        XCTAssertEqual(request["profile_id"] as? String, "bruce")
        XCTAssertEqual(request["confirm"] as? String, "bruce")
        XCTAssertEqual(deleted.backup?.contains("bruce"), true)
        XCTAssertNil(deleted.turnedOn, "another one was on already")
        XCTAssertNil(gateway.news)
        XCTAssertFalse(gateway.profiles.contains { $0.profile_id == "bruce" })
        XCTAssertEqual(gateway.enabledProfiles.map(\.profile_id), ["default"])
        XCTAssertEqual(gateway.activeProfileId, "default", "moved off the deleted agent")
        XCTAssertTrue(gateway.timeline.entries(for: "bruce").isEmpty)
    }

    func testDeletingDefaultIsRefused() async {
        let gateway = await connectedGateway()
        let error = await hostError { try await gateway.deleteProfile("default") }
        XCTAssertEqual(error?.code, "CANNOT_DELETE_DEFAULT")
        XCTAssertTrue(gateway.profiles.contains { $0.profile_id == "default" })
    }

    func testFailedDeleteKeepsEverything() async {
        let gateway = await connectedGateway()
        host.failNextDelete = true
        let error = await hostError { try await gateway.deleteProfile("bruce") }
        XCTAssertEqual(error?.code, "BACKUP_FAILED")
        XCTAssertEqual(gateway.enabledProfiles.map(\.profile_id), ["default", "bruce"])
    }

    // MARK: - The last agent that was on goes (2026-12-24)

    func testDeletingTheOnlyAgentThatIsOnSwitchesOnDefault() async throws {
        let gateway = await connectedGateway(choose: ["bruce"])
        let deleted = try await gateway.deleteProfile("bruce", quietly: true)
        XCTAssertFalse(gateway.needsProfileChoice, "not back to setup")
        XCTAssertEqual(gateway.enabledProfiles.map(\.profile_id), ["default"])
        XCTAssertEqual(gateway.activeProfileId, "default")
        XCTAssertEqual(deleted.turnedOn?.profile_id, "default")
        XCTAssertNil(gateway.news, "the page says it itself")
        XCTAssertEqual(AgentChoice.deleted("Bruce", on: "Studio", turnedOn: "Default"),
                       "Bruce is deleted. A backup is on Studio. Default is on now, so this iPhone still has an agent.")
    }

    func testTheOnlyAgentThatIsOnIsDeletedElsewhere() async throws {
        let gateway = await connectedGateway(choose: ["bruce"])
        host.profiles.removeAll { $0["profile_id"] == "bruce" }
        host.broadcastProfiles()
        let stoodIn = await waitUntil { gateway.enabledProfiles.map(\.profile_id) == ["default"] }
        XCTAssertTrue(stoodIn)
        XCTAssertEqual(gateway.news, "Default is on now, so this iPhone still has an agent.")
    }

    func testTheFirstOneLeftStandsInWithoutADefault() {
        XCTAssertEqual(GatewayClient.standIn(among: ["ann", "default"]), "default")
        XCTAssertEqual(GatewayClient.standIn(among: ["ann", "bob"]), "ann")
        XCTAssertNil(GatewayClient.standIn(among: []))
    }

    // MARK: - The connection drops while an agent is created or deleted (2026-12-24)

    /// Starts `work`, drops the connection once the host has the request, then `meanwhile` happens on the
    /// instance and the phone comes back.
    private func dropped(_ gateway: GatewayClient, during type: String, meanwhile: () -> Void,
                         _ work: @escaping @MainActor () async throws -> Void) async -> Task<HostError?, Never> {
        let before = host.received(type: type).count
        let task = Task { @MainActor in await self.hostError(work) }
        _ = await waitUntil { self.host.received(type: type).count > before }
        host.dropConnections()
        let checking = await waitUntil { gateway.checkingAgents && gateway.state == .disconnected }
        XCTAssertTrue(checking, "says it's checking")
        meanwhile()
        await gateway.resumeSavedSession()
        return task
    }

    func testADeleteThatWentThroughAnywayIsReportedAsDone() async {
        for changing in [false, nil] as [Bool?] {  // nil: today's plugin doesn't say
            host.profiles = [["profile_id": "default", "name": "Default", "avatar": "x"], ["profile_id": "bruce", "name": "Bruce", "avatar": "x"]]
            let gateway = await connectedGateway(choose: ["bruce"])
            host.ignoreDeletes = true
            host.agentsChanging = changing
            var deleted: GatewayClient.DeletedAgent?
            let error = await dropped(gateway, during: "profile.delete",
                                      meanwhile: { self.host.profiles.removeAll { $0["profile_id"] == "bruce" } }) {
                deleted = try await gateway.deleteProfile("bruce", quietly: true)
            }.value
            XCTAssertNil(error)
            XCTAssertEqual(deleted?.turnedOn?.profile_id, "default")
            XCTAssertNil(deleted?.backup, "where it is wasn't heard")
            XCTAssertEqual(gateway.enabledProfiles.map(\.profile_id), ["default"])
            XCTAssertFalse(gateway.checkingAgents)
            XCTAssertEqual(host.received(type: "profile.delete").count, changing == false ? 1 : 2, "never asked twice")
        }
    }

    func testADeleteThatDidntHappenSaysSo() async {
        let gateway = await connectedGateway()
        host.ignoreDeletes = true
        let error = await dropped(gateway, during: "profile.delete", meanwhile: {}) { try await gateway.deleteProfile("bruce") }.value
        XCTAssertEqual(error?.code, GatewayClient.agentNotDone)
        XCTAssertEqual(gateway.enabledProfiles.map(\.profile_id), ["default", "bruce"])
    }

    func testStillRunningWaitsForTheInstanceToFinish() async throws {
        let gateway = await connectedGateway()
        gateway.agentCheckWait = 0.3
        host.ignoreCreates = true
        var created: ProfileData?
        // It's in the list already, but still being copied.
        let task = await dropped(gateway, during: "profile.create", meanwhile: {
            self.host.agentsChanging = true
            self.host.profiles.append(["profile_id": "research", "name": "Research", "avatar": "x"])
        }) { created = try await gateway.createProfile(name: "Research") }
        try await Task.sleep(nanoseconds: 900_000_000)
        XCTAssertTrue(gateway.checkingAgents, "keeps waiting while the instance works on it")
        host.agentsChanging = false
        host.broadcastProfiles()
        let error = await task.value
        XCTAssertNil(error)
        XCTAssertEqual(created?.profile_id, "research")
        XCTAssertTrue(gateway.enabledProfiles.contains { $0.profile_id == "research" }, "switched on")
        XCTAssertEqual(gateway.activeProfileId, "research")
    }

    func testAnAgentThatTurnsUpLaterIsSwitchedOn() async throws {
        let gateway = await connectedGateway()
        gateway.agentCheckWait = 0.3
        host.ignoreCreates = true
        host.agentsChanging = nil
        let error = await dropped(gateway, during: "profile.create", meanwhile: {}) { try await gateway.createProfile(name: "Research") }.value
        XCTAssertEqual(error?.code, GatewayClient.agentUnsure, "today's plugin can't say yet")
        XCTAssertEqual(AgentChoice.Failure("Couldn't Create the Agent", error!).title, "Can't Tell Yet")
        host.profiles.append(["profile_id": "research", "name": "Research", "avatar": "x"])
        host.broadcastProfiles()
        let on = await waitUntil { gateway.enabledProfiles.contains { $0.profile_id == "research" } }
        XCTAssertTrue(on)
        XCTAssertEqual(gateway.news, "Research is ready.")
    }

    func testThePhoneWaitsLongerThanTheInstanceMayTake() {
        XCTAssertGreaterThan(GatewayClient.createWait, 180)
        XCTAssertGreaterThan(GatewayClient.deleteWait, 180 + 180, "the backup, then the delete")
    }

    // MARK: - Setup keeps what was filled in (2026-12-24)

    func testSetupKeepsItsDraftThroughADroppedConnection() async throws {
        let gateway = await connectedGateway(choose: nil)
        gateway.setupDraft = .init(name: "Sam", selected: ["bruce"])
        host.dropConnections()
        _ = await waitUntil { gateway.state == .disconnected }
        await gateway.resumeSavedSession()
        XCTAssertTrue(gateway.needsProfileChoice)
        XCTAssertEqual(gateway.setupDraft, .init(name: "Sam", selected: ["bruce"]))
        gateway.chooseProfiles(["bruce"])
        XCTAssertNil(gateway.setupDraft, "done with Continue")
    }

    // MARK: - Other phones

    func testOtherPhonesUpdateLiveWhenAgentsChange() async throws {
        let phoneA = await connectedGateway()
        let phoneB = await connectedGateway()
        phoneB.switchToProfile("bruce")

        try await phoneA.createProfile(name: "Research")
        let sawCreate = await waitUntil { phoneB.profiles.contains { $0.profile_id == "research" } }
        XCTAssertTrue(sawCreate)
        XCTAssertFalse(phoneB.enabledProfiles.contains { $0.profile_id == "research" },
                       "new agents are offered, not switched on, on other phones")

        try await phoneA.deleteProfile("bruce")
        let sawDelete = await waitUntil { !phoneB.profiles.contains { $0.profile_id == "bruce" } }
        XCTAssertTrue(sawDelete)
        XCTAssertEqual(phoneB.activeProfileId, "default")
        XCTAssertTrue(phoneB.timeline.entries(for: "bruce").isEmpty)
    }

    // MARK: - Manage Agents in words (2026-12-24)

    func testOnlyTheDefaultAgentStays() {
        XCTAssertFalse(AgentChoice.canDelete("default"))
        XCTAssertTrue(AgentChoice.canDelete("bruce"))
        XCTAssertEqual(AgentChoice.deleteWarning("Bruce", on: "Studio"),
                       "This deletes the Bruce agent on Studio, including its settings, memory and chats. A backup is saved on the Hermes instance first.")
    }

    func testTheHeadingCountsWhoShows() {
        XCTAssertEqual(AgentChoice.heading(on: 1, of: 1), "On This iPhone")
        XCTAssertEqual(AgentChoice.heading(on: 2, of: 20), "2 of 20 on This iPhone")
        XCTAssertEqual(AgentChoice.heading(on: 3, of: 3), "All 3 on This iPhone")
    }

    func testAddAnAgentSaysWhatIsMissing() {
        XCTAssertEqual(AgentChoice.addButton(name: " ", taken: []).title, "Give It a Name")
        XCTAssertEqual(AgentChoice.addButton(name: "!!!", taken: []).title, "Use A–Z or Numbers")
        XCTAssertEqual(AgentChoice.addButton(name: "Мария", taken: []).title, "Use A–Z or Numbers")
        let taken = AgentChoice.addButton(name: "BRUCE", taken: ["default", "bruce"])
        XCTAssertEqual(taken.title, "That Name Is Taken")
        XCTAssertFalse(taken.ready)
        XCTAssertTrue(AgentChoice.addButton(name: "Research Assistant", taken: ["bruce"]).ready)
    }
}
