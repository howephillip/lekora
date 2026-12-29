import XCTest
@testable import Lekora

/// Several Hermes computers in one app (docs/multiple-instances.md).
@MainActor
final class MultipleComputersTests: XCTestCase {
    private var pi: FakeHost!
    private var mac: FakeHost!

    override func setUp() async throws {
        pi = try FakeHost(instanceId: "inst_pi", instanceName: "Pi")
        mac = try FakeHost(instanceId: "inst_mac", instanceName: "omacron")
        // Both have an agent called "default".
        pi.profiles = [["profile_id": "default", "name": "Default", "avatar": "sparkles"]]
        mac.profiles = [["profile_id": "default", "name": "Default", "avatar": "sparkles"]]
        pi.history = [(1, "assistant", "From the Pi", "default")]
        mac.history = [(1, "assistant", "From the Mac", "default")]
        try await pi.start()
        try await mac.start()
    }

    override func tearDown() async throws {
        pi.stop()
        mac.stop()
    }

    private func saved(_ host: FakeHost) -> SavedHost {
        SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                  deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                  enabledProfileIds: ["default"], activeProfileId: "default")
    }

    private func model(_ store: InMemoryCredentialStore) -> HostsModel {
        HostsModel(keychain: store) { start in GatewayClient(keychain: store, requireTLS: false, start: start) }
    }

    /// Connects every computer and waits for their messages to arrive.
    private func connectAll(_ hosts: HostsModel) async {
        await hosts.resumeAll()
        _ = await waitUntil { hosts.clients.allSatisfy { !$0.timeline.entries(for: "default").isEmpty } }
    }

    private func bothSaved() throws -> InMemoryCredentialStore {
        let store = InMemoryCredentialStore()
        try saved(pi).save(to: store)
        try saved(mac).save(to: store)
        return store
    }

    // MARK: - Saved on the phone

    func testAnOldSinglePairingMovesOver() throws {
        let store = InMemoryCredentialStore()
        for (key, value) in ["instance_id": "inst_pi", "instance_name": "Pi", "device_id": "dev_1",
                             "device_token": "tok_good", "endpoints": "wss://pi:1", "cert_pin": "abc",
                             "enabled_profiles": "default\nwork", "active_profile": "work"] {
            try store.save(key: key, value: value)
        }
        let hosts = SavedHost.loadAll(from: store)
        XCTAssertEqual(hosts.map(\.instanceId), ["inst_pi"])
        XCTAssertEqual(hosts.first?.enabledProfileIds, ["default", "work"])
        XCTAssertEqual(hosts.first?.certPin, "abc")
        XCTAssertNil(store.values["device_token"], "the old keys are gone")
        XCTAssertEqual(store.values["host.inst_pi.device_token"], "tok_good")
        XCTAssertEqual(SavedHost.loadAll(from: store).count, 1, "moved only once")
    }

    func testForgettingOneKeepsTheOther() throws {
        let store = try bothSaved()
        XCTAssertEqual(SavedHost.loadAll(from: store).map(\.instanceId), ["inst_pi", "inst_mac"])
        SavedHost.clear(instanceId: "inst_pi", from: store)
        XCTAssertEqual(SavedHost.loadAll(from: store).map(\.instanceId), ["inst_mac"])
        XCTAssertNil(store.values["host.inst_pi.device_token"])
    }

    /// Home froze with 17 saved instances: working out one's colours doubled with every instance before it.
    func testColoursStayQuickWithManyInstances() throws {
        let store = InMemoryCredentialStore()
        for n in 0..<30 {
            try SavedHost(instanceId: "inst_\(n)", instanceName: "Host \(n)", deviceId: "dev_1", deviceToken: "tok",
                          endpoints: ["ws://127.0.0.1:1"], enabledProfileIds: ["default"], activeProfileId: "default").save(to: store)
        }
        let hosts = model(store)
        XCTAssertEqual(hosts.clients.count, 30)
        let started = Date()
        _ = hosts.clients.last?.avatarPalettes
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
    }

    // MARK: - Connected to both

    func testBothConnectAndAgentsStaySeparate() async throws {
        let hosts = model(try bothSaved())
        await connectAll(hosts)
        XCTAssertEqual(hosts.clients.count, 2)
        XCTAssertTrue(hosts.hasSeveral)
        let agents = hosts.agentsByRecency
        XCTAssertEqual(Set(agents.map(\.key)), [AgentKey(instanceId: "inst_pi", profileId: "default"),
                                               AgentKey(instanceId: "inst_mac", profileId: "default")])
        let piClient = try XCTUnwrap(hosts.client(for: "inst_pi"))
        let macClient = try XCTUnwrap(hosts.client(for: "inst_mac"))
        XCTAssertEqual(piClient.timeline.entries(for: "default").map(\.text), ["From the Pi"])
        XCTAssertEqual(macClient.timeline.entries(for: "default").map(\.text), ["From the Mac"])
        XCTAssertNotEqual(piClient.avatarPalettes["default"], macClient.avatarPalettes["default"],
                          "two agents called default get different colours")

        // Sending goes to the right computer only.
        await macClient.sendMessage("Hi Mac")
        let ok348 = await waitUntil { self.mac.received(type: "chat.send").count == 1 }
        XCTAssertTrue(ok348)
        XCTAssertTrue(pi.received(type: "chat.send").isEmpty)
    }

    func testNewestConversationFirstAcrossComputers() async throws {
        pi.messageTime = "2026-11-10T09:00:00Z"
        mac.messageTime = "2026-11-10T10:00:00Z"
        let hosts = model(try bothSaved())
        await connectAll(hosts)
        XCTAssertEqual(hosts.agentsByRecency.map(\.key.instanceId), ["inst_mac", "inst_pi"])
    }

    func testOneOfflineDoesNotStopTheOther() async throws {
        mac.stop()
        let hosts = model(try bothSaved())
        await hosts.resumeAll()
        XCTAssertEqual(hosts.clients.count, 2, "the offline computer stays paired")
        guard case .connected = try XCTUnwrap(hosts.client(for: "inst_pi")).state else { return XCTFail("Pi should connect") }
        if case .connected = try XCTUnwrap(hosts.client(for: "inst_mac")).state { XCTFail("the Mac is off") }
    }

    func testMessagesForAnotherComputerAreIgnored() async throws {
        let store = InMemoryCredentialStore()
        try saved(pi).save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.resumeSavedSession()
        pi.pretendInstanceId = "inst_somewhere_else"
        pi.say(profile: "default", text: "Not for you")
        pi.pretendInstanceId = nil
        pi.say(profile: "default", text: "For you")
        let ok340 = await waitUntil { gateway.timeline.entries(for: "default").contains { $0.text == "For you" } }
        XCTAssertTrue(ok340)
        XCTAssertFalse(gateway.timeline.entries(for: "default").contains { $0.text == "Not for you" })
    }

    // MARK: - Pairing another, renaming, forgetting

    func testPairingASecondComputerKeepsTheFirst() async throws {
        let store = InMemoryCredentialStore()
        try saved(pi).save(to: store)
        let hosts = model(store)
        await hosts.resumeAll()
        let pairing = hosts.pairing
        await pairing.pairAndConnect(pairingToken: mac.validPairingToken, instanceId: mac.instanceId,
                                     candidateEndpoints: [mac.endpoint])
        XCTAssertEqual(hosts.clients.map { $0.savedHost?.instanceId }, ["inst_pi", "inst_mac"])
        XCTAssertFalse(hosts.pairing === pairing, "a fresh client waits for the next pairing")
        XCTAssertEqual(SavedHost.loadAll(from: store).map(\.instanceId), ["inst_pi", "inst_mac"])
        guard case .connected = try XCTUnwrap(hosts.client(for: "inst_pi")).state else { return XCTFail("Pi still connected") }
    }

    func testPairingTheSameComputerAgainReplacesIt() async throws {
        let store = InMemoryCredentialStore()
        try saved(pi).save(to: store)
        let hosts = model(store)
        await hosts.resumeAll()
        let old = try XCTUnwrap(hosts.clients.first)
        await hosts.pairing.pairAndConnect(pairingToken: pi.validPairingToken, instanceId: pi.instanceId,
                                           candidateEndpoints: [pi.endpoint])
        XCTAssertEqual(hosts.clients.count, 1)
        XCTAssertFalse(hosts.clients.first === old)
    }

    // MARK: - An opened pairing link

    private func link(to host: FakeHost, as id: String? = nil) throws -> String {
        var link = URLComponents()
        link.scheme = "lekora-pair"
        link.host = "pair"
        link.queryItems = [URLQueryItem(name: "token", value: host.validPairingToken),
                           URLQueryItem(name: "instance_id", value: id ?? host.instanceId),
                           URLQueryItem(name: "endpoints", value: host.endpoint)]
        return try XCTUnwrap(link.string)
    }

    func testAnOpenedLinkConnectsOnlyAfterAYes() async throws {
        let hosts = model(InMemoryCredentialStore())
        hosts.openedPairingLink(try link(to: mac))
        let asked = try XCTUnwrap(hosts.question)
        XCTAssertNil(asked.replaces)
        XCTAssertTrue(asked.message.contains("127.0.0.1"), "says where it leads")
        XCTAssertEqual(hosts.pairing.state, .disconnected, "nothing happens before the answer")

        hosts.answer(asked, connect: false)
        XCTAssertNil(hosts.question)
        hosts.answer(asked, connect: true)
        XCTAssertEqual(hosts.pairing.state, .disconnected, "answered already")
        XCTAssertTrue(mac.received(type: "pair.request").isEmpty)

        hosts.openedPairingLink(try link(to: mac))
        hosts.answer(try XCTUnwrap(hosts.question), connect: true)
        let connected = await waitUntil { hosts.client(for: "inst_mac") != nil }
        XCTAssertTrue(connected)
    }

    /// Someone else's link with the Pi's id would take its place: it says so, and a no changes nothing.
    func testAnOpenedLinkWarnsBeforeReplacingAnInstance() async throws {
        let hosts = model(try bothSaved())
        let old = try XCTUnwrap(hosts.client(for: "inst_pi"))
        hosts.openedPairingLink(try link(to: mac, as: "inst_pi"))
        let first = try XCTUnwrap(hosts.question)
        XCTAssertEqual(first.replaces, "Pi")
        XCTAssertEqual(first.title, "Replace Pi?")
        XCTAssertEqual(first.action, "Replace")

        hosts.openedPairingLink(try link(to: pi))
        hosts.answer(first, connect: true)
        XCTAssertEqual(hosts.pairing.state, .disconnected, "a newer link's question isn't answered by the older one's yes")
        hosts.answer(try XCTUnwrap(hosts.question), connect: false)
        XCTAssertTrue(hosts.client(for: "inst_pi") === old)
        XCTAssertTrue(mac.received(type: "pair.request").isEmpty)
        XCTAssertTrue(pi.received(type: "pair.request").isEmpty)
    }

    func testABrokenLinkAsksNothing() {
        let hosts = model(InMemoryCredentialStore())
        hosts.openedPairingLink("lekora-pair://pair?token=x")
        XCTAssertNil(hosts.question)
        XCTAssertEqual(hosts.pairing.state, .error(PairingLink.ParseError.incomplete.localizedDescription))
    }

    func testWhereALinkLeads() {
        XCTAssertEqual(PairingQuestion.place(["wss://192.168.1.20:4000", "wss://192.168.1.20:4001", "wss://pi.ts.net:4000"]),
                       "192.168.1.20, pi.ts.net")
        XCTAssertEqual(PairingQuestion.place((1...5).map { "wss://10.0.0.\($0):1" }), "10.0.0.1, 10.0.0.2, 10.0.0.3 and 2 more")
    }

    func testRenamingAComputer() async throws {
        let store = InMemoryCredentialStore()
        try saved(pi).save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.resumeSavedSession()
        try await gateway.renameInstance("Home Pi")
        XCTAssertEqual(gateway.savedHost?.instanceName, "Home Pi")
        XCTAssertEqual(SavedHost.load(from: store)?.instanceName, "Home Pi", "kept on the phone too")
        XCTAssertEqual(pi.received(type: "instance.rename").last.flatMap { ($0["data"] as? [String: Any])?["name"] as? String },
                       "Home Pi")

        pi.renameElsewhere("Office Pi")  // from another phone
        let ok949 = await waitUntil { gateway.savedHost?.instanceName == "Office Pi" }
        XCTAssertTrue(ok949)
    }

    /// What the agents call you (docs/your-name.md): kept on the instance, not the phone.
    func testYourNameIsKeptOnTheInstance() async throws {
        pi.userName = "Phil"
        let store = InMemoryCredentialStore()
        try saved(pi).save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.resumeSavedSession()
        XCTAssertEqual(gateway.userName, "Phil", "a new phone gets it from the instance")
        try await gateway.setUserName("Phillip")
        XCTAssertEqual(gateway.userName, "Phillip")
        XCTAssertEqual(pi.userName, "Phillip")
        pi.userNameElsewhere("P")  // changed on another phone
        let followed = await waitUntil { gateway.userName == "P" }
        XCTAssertTrue(followed)
    }

    func testAnOlderPluginHasNoNameToAskFor() async throws {
        pi.userName = nil
        let store = InMemoryCredentialStore()
        try saved(pi).save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.resumeSavedSession()
        XCTAssertNil(gateway.userName, "setup doesn't ask; Your Name says it needs updating")
    }

    func testTheNameFromTheComputerWinsOnConnect() async throws {
        let store = InMemoryCredentialStore()
        var old = saved(pi)
        old.instanceName = "Old name"
        try old.save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.resumeSavedSession()
        XCTAssertEqual(gateway.savedHost?.instanceName, "Pi")
    }

    func testForgettingOneComputer() async throws {
        let store = try bothSaved()
        let hosts = model(store)
        await hosts.resumeAll()
        let message = await hosts.forget(try XCTUnwrap(hosts.client(for: "inst_mac")))
        XCTAssertNil(message, "the Mac removed this phone")
        XCTAssertTrue(mac.unpaired)
        XCTAssertEqual(hosts.clients.map { $0.savedHost?.instanceId }, ["inst_pi"])
        XCTAssertEqual(SavedHost.loadAll(from: store).map(\.instanceId), ["inst_pi"])
        guard case .connected = try XCTUnwrap(hosts.client(for: "inst_pi")).state else { return XCTFail("Pi unaffected") }
    }

    // MARK: - The side menu

    func testTheMenuFollowsTheFinger() {
        XCTAssertEqual(SideMenuMotion.shown(open: false, travel: 76, width: 304), 0.25, accuracy: 0.001)
        XCTAssertEqual(SideMenuMotion.shown(open: true, travel: -76, width: 304), 0.75, accuracy: 0.001)
        XCTAssertEqual(SideMenuMotion.shown(open: false, travel: 500, width: 304), 1, "no further than open")
        XCTAssertEqual(SideMenuMotion.shown(open: false, travel: -40, width: 304), 0, "dragged back past the start")
        XCTAssertEqual(SideMenuMotion.shown(open: true, travel: 40, width: 304), 1)
        XCTAssertEqual(SideMenuMotion.shown(open: true, travel: -10, width: 0), 1)
    }

    func testLettingTheMenuGoSettlesItByPlaceAndSpeed() {
        XCTAssertTrue(SideMenuMotion.settlesOpen(shown: 0.6, velocity: 0))
        XCTAssertFalse(SideMenuMotion.settlesOpen(shown: 0.4, velocity: 0))
        XCTAssertTrue(SideMenuMotion.settlesOpen(shown: 0.1, velocity: 900), "a flick out")
        XCTAssertFalse(SideMenuMotion.settlesOpen(shown: 0.9, velocity: -900), "a flick back")
        XCTAssertFalse(SideMenuMotion.settlesOpen(shown: 0.4, velocity: 100), "too slow to be a flick")
    }

    func testWhichDragsAreTheMenus() {
        XCTAssertTrue(SideMenuMotion.startsAtEdge(2))
        XCTAssertFalse(SideMenuMotion.startsAtEdge(60))
        XCTAssertTrue(SideMenuMotion.claims(opening: true, across: 200, down: 50))
        XCTAssertFalse(SideMenuMotion.claims(opening: true, across: 50, down: 200), "scrolling")
        XCTAssertFalse(SideMenuMotion.claims(opening: true, across: -200, down: 0), "a row's swipe")
        XCTAssertTrue(SideMenuMotion.claims(opening: false, across: -200, down: 50))
        XCTAssertFalse(SideMenuMotion.claims(opening: false, across: 200, down: 0))
        XCTAssertFalse(SideMenuMotion.claims(opening: false, across: -50, down: -200), "scrolling the menu")
    }

    func testTheMenuKeepsTheChosenInstanceWhileItsThere() {
        XCTAssertEqual(SideMenuView.chosen("inst_mac", of: ["inst_pi", "inst_mac"]), "inst_mac")
        XCTAssertEqual(SideMenuView.chosen("inst_gone", of: ["inst_pi", "inst_mac"]), "inst_pi", "forgotten: never nothing")
        XCTAssertEqual(SideMenuView.chosen("", of: ["inst_pi"]), "inst_pi")
        XCTAssertNil(SideMenuView.chosen("inst_mac", of: []))
    }

    func testTheMenuStartsOnThePagesInstance() {
        let ids = ["inst_pi", "inst_mac"]
        XCTAssertEqual(SideMenuView.start(page: .board("inst_mac"), remembered: "inst_pi", of: ids), "inst_mac")
        XCTAssertEqual(SideMenuView.start(page: .home, remembered: "inst_mac", of: ids), "inst_mac")
        XCTAssertEqual(SideMenuView.start(page: .mcp("inst_gone"), remembered: "inst_mac", of: ids), "inst_mac")
    }

    func testAPageOfAForgottenInstanceIsLeft() {
        XCTAssertTrue(SideMenuView.isStranded(.skills("inst_gone"), of: ["inst_pi"]))
        XCTAssertTrue(SideMenuView.isStranded(.analytics(nil), of: ["inst_pi"]))
        XCTAssertFalse(SideMenuView.isStranded(.skills("inst_pi"), of: ["inst_pi"]))
        XCTAssertFalse(SideMenuView.isStranded(.home, of: []))
    }

    // MARK: - Words

    func testWhatAnInstanceSays() {
        let on = GatewayConnectionState.connected(instanceName: "Pi", profileName: "Default")
        XCTAssertEqual(InstanceWords.line(on, via: "wss://192.168.1.20:8790"), "Connected through home \(InstanceWords.wifi)")
        XCTAssertEqual(InstanceWords.line(on, via: "wss://100.90.1.2:8790"), "Connected through Tailscale")
        XCTAssertEqual(InstanceWords.line(on, via: nil), "Connected")
        XCTAssertEqual(InstanceWords.line(.error("x"), via: "wss://100.90.1.2:8790"), "Not connected")
        XCTAssertEqual(InstanceWords.line(.probing, via: nil), "Connecting…")
        XCTAssertNil(InstanceWords.why(on))
        XCTAssertEqual(InstanceWords.why(.error("Can't reach Pi right now.")), "Can't reach Pi right now.")
        XCTAssertFalse(InstanceWords.why(.error(GatewayClient.connectionRefused))?.contains("host") ?? true)
        XCTAssertNil(InstanceWords.agents(0))
        XCTAssertEqual(InstanceWords.agents(1), "1 agent")
        XCTAssertNil(InstanceWords.down([on, .connecting]))
        XCTAssertEqual(InstanceWords.down([.disconnected]), "Not connected")
        XCTAssertEqual(InstanceWords.down([on, .error("x"), .disconnected]), "2 not connected")
    }

    func testInstancesThatNeedALookComeFirst() {
        let on = GatewayConnectionState.connected(instanceName: "", profileName: "")
        let items: [(String, GatewayConnectionState)] = [("a", on), ("b", .error("x")), ("c", on), ("d", .probing)]
        XCTAssertEqual(InstanceWords.notConnectedFirst(items, state: \.1).map(\.0), ["b", "d", "a", "c"])
    }

    func testYourNameSaysWhereItIsntSaved() {
        XCTAssertNil(YourNameWords.notSaved(offline: [], outdated: []))
        XCTAssertEqual(YourNameWords.notSaved(offline: ["Pi"], outdated: []), "Not saved on Pi right now: it isn't connected.")
        XCTAssertEqual(YourNameWords.notSaved(offline: ["Pi", "omacron"], outdated: ["Mac"]),
                       "Not saved on Pi and omacron right now: they aren't connected.\nNot saved on Mac: its Lekora plugin needs updating.")
        XCTAssertEqual(YourNameWords.cleaned("  Phil   H "), "Phil H")
    }

    // MARK: - Trying again, pairing again

    /// "Not connected" and the reason stay while Lekora tries again by itself; the first try says Connecting….
    func testTryingAgainKeepsSayingWhy() async throws {
        let store = InMemoryCredentialStore()
        var host = saved(pi)
        host.endpoints = [pi.endpoint, "ws://10.255.255.1:9"]  // the second never answers, so a try takes a while
        try host.save(to: store)
        let hosts = model(store)
        let client = try XCTUnwrap(hosts.clients.first)
        client.minimumRetryInterval = 0
        XCTAssertEqual(hosts.shownState(of: client), .disconnected)

        let first = Task { await hosts.resumeAll() }
        let started = await waitUntil { client.state == .probing || InstanceWords.health(client.state) == .connected }
        XCTAssertTrue(started)
        XCTAssertNotEqual(InstanceWords.health(hosts.shownState(of: client)), .down, "nothing went wrong yet")
        await first.value
        XCTAssertEqual(InstanceWords.health(hosts.shownState(of: client)), .connected)

        pi.stop()
        let dropped = await waitUntil { client.state == .disconnected }
        XCTAssertTrue(dropped)
        let retry = Task { await client.resumeSavedSession() }
        let trying = await waitUntil { client.state == .probing }
        XCTAssertTrue(trying)
        XCTAssertEqual(hosts.shownState(of: client), .disconnected)
        XCTAssertEqual(InstanceWords.down(hosts.clients.map(hosts.shownState)), "Not connected", "the menu doesn't flicker")
        await retry.value
        guard case .error = client.state else { return XCTFail("\(client.state)") }
        let reason = InstanceWords.why(client.state)

        let again = Task { await client.resumeSavedSession() }
        let tryingAgain = await waitUntil { client.state == .probing }
        XCTAssertTrue(tryingAgain)
        XCTAssertEqual(InstanceWords.why(hosts.shownState(of: client)), reason)
        again.cancel()
        await again.value
    }

    /// Home's pages and sheets keep the instance's id, not its client: paired again, that's another client.
    func testAnInstancePairedAgainIsFoundByItsId() async throws {
        let store = try bothSaved()
        let hosts = model(store)
        await hosts.resumeAll()
        let old = try XCTUnwrap(hosts.client(for: "inst_pi"))
        let sheet = try XCTUnwrap(AgentsHomeView.OnInstance(old))
        let page = SideMenuView.Place.board(old.savedHost?.instanceId)
        await hosts.pairing.pairAndConnect(pairingToken: pi.validPairingToken, instanceId: pi.instanceId,
                                           candidateEndpoints: [pi.endpoint])
        let now = try XCTUnwrap(page.instance.flatMap { hosts.client(for: $0) })
        XCTAssertFalse(now === old)
        XCTAssertTrue(hosts.client(for: sheet.id) === now)
        XCTAssertEqual(InstanceWords.health(now.state), .connected)
        XCTAssertFalse(SideMenuView.isStranded(page, of: hosts.clients.compactMap { $0.savedHost?.instanceId }))
        XCTAssertNil(AgentsHomeView.OnInstance(nil))
    }

    func testDeletingSaysOnWhichInstance() throws {
        let hosts = model(try bothSaved())
        let mac = try XCTUnwrap(hosts.client(for: "inst_mac"))
        let bruce = ProfileData(profile_id: "bruce", name: "Bruce", avatar: "sparkles")
        XCTAssertTrue(HomeDelete.agent(mac, bruce).message.contains("Bruce agent on omacron"))
        XCTAssertEqual(HomeDelete.groupWarning("Trip", on: "Pi"),
                       "This deletes the Trip group on Pi. Its messages are deleted on every phone. The agents in it stay.")
    }

    func testAnAddressOfThisDevice() {
        for endpoint in ["wss://127.0.0.1:8790", "ws://localhost:1", "wss://[::1]:8790", "wss://127.0.1.1:1"] {
            XCTAssertEqual(InstanceWords.address(endpoint).title, "This device", endpoint)
        }
        XCTAssertEqual(InstanceWords.address("wss://127.example.com:1").title, "Internet")
        XCTAssertEqual(InstanceWords.address("wss://192.168.1.20:1").title, "Home network")
        XCTAssertEqual(InstanceWords.address("wss://pi.tail1.ts.net:1").title, "Tailscale")
        XCTAssertEqual(InstanceWords.line(.connected(instanceName: "", profileName: ""), via: "wss://127.0.0.1:1"), "Connected on this device")
    }
}
