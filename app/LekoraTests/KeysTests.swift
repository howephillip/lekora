import XCTest
@testable import Lekora

/// Keys (docs/keys.md, protocol.md §34): what the app sends and reads, and that a key's value is never kept.
@MainActor
final class KeysTests: XCTestCase {
    private var host: FakeHost!
    private var directory: URL!

    /// Obviously fake.
    private let value = "not-a-real-key-0000"

    override func setUp() async throws {
        host = try FakeHost()
        host.profiles = [["profile_id": "default", "name": "Lauren", "avatar": "sparkles"],
                         ["profile_id": "coder", "name": "Atlas", "avatar": "sparkles"]]
        host.history = [(1, "assistant", "Hi", "default")]
        host.hasKeys = true
        host.keysListed = [
            .init(name: "OPENROUTER_API_KEY", label: "OpenRouter", group: "models", url: "https://openrouter.ai/keys"),
            .init(name: "TELEGRAM_BOT_TOKEN", label: "Telegram", group: "chat_apps", oneAgent: true),
        ]
        host.keysSaved = ["OPENROUTER_API_KEY": ["default": "not-a-real-key-1111", "coder": "not-a-real-key-2222"]]
        try await host.start()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("keys-\(UUID().uuidString)")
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
                      enabledProfileIds: ["default", "coder"], activeProfileId: "default").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false, cacheStore: ChatCacheStore(directory: directory))
        await gateway.resumeSavedSession()
        _ = await waitUntil { !gateway.timeline.entries.isEmpty }
        return gateway
    }

    private func sent(_ type: String) -> [[String: Any]] {
        host.received(type: type).map { $0["data"] as? [String: Any] ?? [:] }
    }

    /// Everything the app has written for this instance, as one text.
    private func written() -> String {
        let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
        return files.compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined()
    }

    private func dumped(_ thing: Any) -> String {
        var text = ""
        dump(thing, to: &text)
        return text + "\(thing)" + String(reflecting: thing)
    }

    func testThereAreKeysOnlyWhenThePluginSaysSo() async throws {
        let with = try await connected()
        XCTAssertTrue(with.hasKeys)
        host.hasKeys = false
        let without = try await connected()
        XCTAssertFalse(without.hasKeys, "an older plugin")
    }

    func testTheListComesWithoutValues() async throws {
        host.keysUnreadable = ["coder"]
        let gateway = try await connected()
        let list = try await gateway.listKeys()

        XCTAssertEqual(list.keys.map(\.id), ["OPENROUTER_API_KEY", "TELEGRAM_BOT_TOKEN"])
        XCTAssertEqual(list.unreadable, ["coder"])
        let first = try XCTUnwrap(list.keys.first)
        XCTAssertEqual(first.label, "OpenRouter")
        XCTAssertEqual(first.group, "models")
        XCTAssertEqual(first.url, "https://openrouter.ai/keys")
        XCTAssertEqual(first.same, false, "they hold different keys")
        XCTAssertEqual(first.agents, [HermesKeyAgent(profile_id: "default", last4: "1111")])
        XCTAssertTrue(try XCTUnwrap(first.agents.first).isSet, "`set` left out means set")
        XCTAssertEqual(list.keys.last?.one_agent, true)
        XCTAssertEqual(list.keys.last?.agents, [])
        XCTAssertNil(host.received(type: "keys.list").first?["profile_id"], "these name their agents themselves")
        XCTAssertFalse(dumped(list).contains("not-a-real-key"))
    }

    func testEveryStateAnAgentCanBeInIsRead() throws {
        let json = #"""
        {"name":"OPENROUTER_API_KEY","label":"OpenRouter","group":"models","agents":[
          {"profile_id":"default","last4":"0000"},
          {"profile_id":"scout","from":"outside"},
          {"profile_id":"bruce","signed_in":true,"set":false}]}
        """#
        let key = try JSONDecoder().decode(HermesKey.self, from: Data(json.utf8))
        XCTAssertNil(key.url)
        XCTAssertNil(key.one_agent)
        XCTAssertNil(key.same)
        XCTAssertEqual(key.agents.map(\.isSet), [true, true, false])
        XCTAssertEqual(key.agents.map(\.from), [nil, "outside", nil])
        XCTAssertEqual(key.agents.last?.signed_in, true)

        let list = try JSONDecoder().decode(HermesKeysList.self, from: Data(#"{"keys":[]}"#.utf8))
        XCTAssertNil(list.unreadable)
    }

    func testSavingSendsItOnceAndSaysHowItWent() async throws {
        host.keysFail = ["coder"]
        host.keysRestart = ["default"]
        let gateway = try await connected()
        let change = try await gateway.setKey("OPENROUTER_API_KEY", value: value, for: ["default", "coder"])

        XCTAssertEqual(sent("keys.set").count, 1)
        XCTAssertEqual(sent("keys.set").first?["name"] as? String, "OPENROUTER_API_KEY")
        XCTAssertEqual(sent("keys.set").first?["value"] as? String, value)
        XCTAssertEqual(sent("keys.set").first?["agents"] as? [String], ["default", "coder"])
        XCTAssertNil(host.received(type: "keys.set").first?["profile_id"])
        XCTAssertEqual(change.changed, ["default"])
        XCTAssertNil(change.removed)
        XCTAssertEqual(change.failed, [HermesKeyFailure(profile_id: "coder", reason: "Couldn't save it for this agent.")])
        XCTAssertEqual(change.restart, ["default"])
        XCTAssertEqual(change.key.agents.first?.last4, "0000")
        XCTAssertFalse(dumped(change).contains(value))
    }

    func testRemovingIt() async throws {
        let gateway = try await connected()
        let change = try await gateway.removeKey("OPENROUTER_API_KEY", from: ["default", "coder"])
        XCTAssertEqual(sent("keys.remove").first?["name"] as? String, "OPENROUTER_API_KEY")
        XCTAssertEqual(sent("keys.remove").first?["agents"] as? [String], ["default", "coder"])
        XCTAssertNil(sent("keys.remove").first?["value"])
        XCTAssertEqual(change.removed, ["default", "coder"])
        XCTAssertEqual(change.key.agents, [])

        do {
            _ = try await gateway.removeKey("OPENROUTER_API_KEY", from: ["default"])
            XCTFail("gone")
        } catch let refusal as HostError {
            XCTAssertEqual(refusal.code, "NOT_FOUND")
        }
    }

    func testAChangeElsewhereIsCounted() async throws {
        let gateway = try await connected()
        let before = gateway.keysChanges
        host.push(type: "keys.changed", data: [:])
        let counted = await waitUntil { gateway.keysChanges == before + 1 }
        XCTAssertTrue(counted)
    }

    func testARefusalGivesThePluginsReason() async throws {
        let gateway = try await connected()
        host.keysRefusal = ("KEY_REFUSED", "Lekora never changes that one.")
        do {
            _ = try await gateway.setKey("SUDO_PASSWORD", value: value, for: ["default"])
            XCTFail("refused")
        } catch let refusal as HostError {
            XCTAssertEqual(refusal, HostError(code: "KEY_REFUSED", reason: "Lekora never changes that one."))
            XCTAssertFalse(dumped(refusal).contains(value))
        }
    }

    func testNotConnectedSendsNothingThenOrLater() async throws {
        let gateway = try await connected()
        host.stop()
        _ = await waitUntil { !gateway.isOnline }
        do {
            _ = try await gateway.setKey("OPENROUTER_API_KEY", value: value, for: ["default"])
            XCTFail("offline")
        } catch {
            XCTAssertEqual((error as? HostError)?.code, "DISCONNECTED")
            XCTAssertFalse(dumped(error).contains(value))
        }
        XCTAssertTrue(gateway.outbox.isEmpty)
        XCTAssertTrue(sent("keys.set").isEmpty)
        gateway.saveCacheNow()
        XCTAssertFalse(written().contains(value))
    }

    func testAValueIsNeverWrittenDown() async throws {
        let gateway = try await connected()
        _ = try await gateway.setKey("OPENROUTER_API_KEY", value: value, for: ["default"])
        XCTAssertTrue(gateway.outbox.isEmpty)
        gateway.saveCacheNow()
        XCTAssertTrue(written().contains("Hi"), "the chat is kept")
        XCTAssertFalse(written().contains(value))
    }

    func testAKeyCantBePrintedByAccident() {
        let request = HermesKeySetRequest(name: "HOME_SERVER_TOKEN", value: value, agents: ["default"])
        let envelope = Envelope(type: "keys.set", instance_id: "i", data: request)
        for thing in [request, envelope] as [Any] {
            XCTAssertFalse(dumped(thing).contains(value), dumped(thing))
        }
    }

    // MARK: - A name of your own

    private func unlocked() async throws -> (GatewayClient, KeysModel) {
        let gateway = try await connected()
        let model = KeysModel(gateway: gateway, authenticator: LetsIn(), cover: NoCover())
        await model.unlock()
        await model.load()
        return (gateway, model)
    }

    func testANameIsKeptAsTypedAndOnlyDerivedForWhatItsSavedAs() {
        XCTAssertEqual(KeysText.label("  11 Labs \n"), "11 Labs")
        XCTAssertEqual(KeysText.derivedName("garage door"), "GARAGE_DOOR_API_KEY")
        XCTAssertEqual(KeysText.derivedName("AIML"), "AIML_API_KEY")
        XCTAssertEqual(KeysText.derivedName("Home server token"), "HOME_SERVER_TOKEN", "already ends like a key")
        XCTAssertEqual(KeysText.derivedName("hostinger api-key"), "HOSTINGER_API_KEY")
        XCTAssertEqual(KeysText.derivedName("11 Labs"), "MY_11_LABS_API_KEY", "a name starts with a letter")
        XCTAssertEqual(KeysText.derivedName("Gateway"), "MY_GATEWAY_API_KEY", "a refused start")
        XCTAssertEqual(KeysText.derivedName("Café"), "CAFE_API_KEY")
        XCTAssertEqual(KeysText.derivedName("车库"), "EC2299D5_API_KEY", "as the computer marks them")
        XCTAssertEqual(KeysText.derivedName("straße ключ"), "STRASSE_73508B08_API_KEY")
        XCTAssertEqual(KeysText.derivedName("Bob's Keys"), "BOBS_KEYS_API_KEY")
        XCTAssertEqual(KeysText.derivedName("hostinger api key 2"), "HOSTINGER_2_API_KEY")
        XCTAssertEqual(KeysText.derivedName("Gateway token"), "MY_GATEWAY_TOKEN")
        XCTAssertEqual(KeysText.derivedName(String(repeating: "a", count: 60) + " b c d").count, 64)
        XCTAssertTrue(KeysText.labelFits(String(repeating: "a", count: 60)))
        XCTAssertNotNil(KeysText.labelProblem(String(repeating: "a", count: 61)))
    }

    func testTheTidyNameIsUsedUnlessYouKeepYours() {
        var naming = KeyNaming(label: "hostingr api")
        XCTAssertEqual(naming.name, KeysText.derivedName("hostingr api"))
        XCTAssertFalse(naming.offersTyped, "nothing else to choose yet")

        naming.answer = HermesKeyCheck(label: "hostingr api", name: "HOSTINGER_API_KEY", title: "Hostinger")
        XCTAssertEqual(naming.name, "HOSTINGER_API_KEY")
        XCTAssertEqual(naming.title, "Hostinger")
        XCTAssertTrue(naming.offersTyped)
        naming.useTyped = true
        XCTAssertEqual(naming.name, KeysText.derivedName("hostingr api"))
        XCTAssertEqual(naming.title, "hostingr api")

        let known = HermesKeyCheck(label: "11 Labs", name: "ELEVENLABS_API_KEY", title: "ElevenLabs",
                                   match: .init(name: "ELEVENLABS_API_KEY", label: "ElevenLabs"))
        XCTAssertEqual(KeyNaming(label: "11 Labs", answer: known).name, "ELEVENLABS_API_KEY")

        let same = HermesKeyCheck(label: "Acme", name: "ACME_API_KEY", title: "Acme")
        XCTAssertFalse(KeyNaming(label: "Acme", answer: same).offersTyped)
    }

    func testASecondKeyTakesTheNextFreeNumber() {
        let next = KeyNaming.another("HOSTINGER_API_KEY", "Hostinger") { $0 == "HOSTINGER_2_API_KEY" }
        XCTAssertEqual(next.name, "HOSTINGER_3_API_KEY")
        XCTAssertEqual(next.title, "Hostinger 3")
        let long = KeyNaming.another(String(repeating: "A", count: 64), String(repeating: "a", count: 60)) { _ in false }
        XCTAssertEqual(long.name.count, 64)
        XCTAssertTrue(long.name.hasSuffix("_2_API_KEY"))
        XCTAssertEqual(KeyNaming.another("GITHUB_TOKEN", "GitHub") { _ in false }.name, "GITHUB_2_TOKEN")
        XCTAssertEqual(long.title.count, 60)
    }

    func testTheNameIsCheckedOnceAndSavedWithItsTitle() async throws {
        host.keysChecks["hostingr api"] = ("HOSTINGER_API_KEY", "Hostinger", nil)
        let (gateway, model) = try await unlocked()

        await model.checkName("hostingr api")
        await model.checkName("hostingr api")
        XCTAssertEqual(sent("keys.check").count, 1)
        XCTAssertEqual(sent("keys.check").first?["label"] as? String, "hostingr api")
        XCTAssertNil(host.received(type: "keys.check").first?["profile_id"])
        let answer = try XCTUnwrap(model.checked("hostingr api"))
        XCTAssertEqual(answer.title, "Hostinger")
        XCTAssertNil(answer.match)

        let naming = KeyNaming(label: "hostingr api", answer: answer)
        try await model.save(naming.name, value: value, for: ["default"], label: naming.title)
        XCTAssertEqual(sent("keys.set").first?["name"] as? String, "HOSTINGER_API_KEY")
        XCTAssertEqual(sent("keys.set").first?["label"] as? String, "Hostinger")
        XCTAssertEqual(model.key("HOSTINGER_API_KEY")?.label, "Hostinger", "the lists show it")
        _ = try await gateway.setKey("OPENROUTER_API_KEY", value: value, for: ["default"])
        XCTAssertNil(sent("keys.set").last?["label"], "left out when there's none")
    }

    func testALateAnswerCountsOnlyForItsOwnName() async throws {
        host.keysChecks["11"] = ("ELEVEN_API_KEY", "Eleven", nil)
        host.keysChecks["11 Labs"] = ("ELEVENLABS_API_KEY", "ElevenLabs", (name: "ELEVENLABS_API_KEY", label: "ElevenLabs"))
        host.keysCheckDelay["11"] = 0.5
        let (_, model) = try await unlocked()

        let old = Task { await model.checkName("11") }
        _ = await waitUntil { model.nameChecks["11"] == .asking }
        await model.checkName("11 Labs")
        XCTAssertEqual(model.checked("11 Labs")?.match?.name, "ELEVENLABS_API_KEY")
        XCTAssertEqual(model.nameChecks["11"], .asking)
        await old.value
        XCTAssertEqual(model.checked("11 Labs")?.title, "ElevenLabs", "the old name's answer changes nothing here")
        XCTAssertEqual(model.checked("11")?.title, "Eleven")
    }

    func testAKeyPastedAsTheNameIsRefused() async throws {
        let (_, model) = try await unlocked()
        host.keysRefusal = ("INVALID_REQUEST", "That looks like a key, not a name.")
        await model.checkName("garage door")
        XCTAssertEqual(model.nameChecks["garage door"], .refused("That looks like a key, not a name."))
    }

    func testAFailedCheckSaysNothingAndLockingForgets() async throws {
        let (_, model) = try await unlocked()
        host.keysRefusal = ("KEYS_FAILED", "Couldn't check.")
        await model.checkName("garage door")
        XCTAssertEqual(model.nameChecks["garage door"], .noAnswer)
        XCTAssertNil(model.checked("garage door"))
        XCTAssertNil(model.failure)
        XCTAssertEqual(KeyNaming(label: "garage door").name, "GARAGE_DOOR_API_KEY")

        model.lock()
        XCTAssertTrue(model.nameChecks.isEmpty)
        await model.checkName("garage door")
        XCTAssertEqual(sent("keys.check").count, 1, "nothing is asked while it's locked")
    }

    // MARK: - Where a key of your own is listed

    func testTheSuggestedCategoryIsUsedUnlessYouPickAnother() {
        var naming = KeyNaming(label: "hostingr api")
        XCTAssertNil(naming.category, "not asked yet")
        naming.answer = HermesKeyCheck(label: "hostingr api", name: "HOSTINGER_API_KEY", title: "Hostinger", group: "tools")
        XCTAssertEqual(naming.category, "tools")
        naming.useTyped = true
        XCTAssertEqual(naming.category, "tools", "keeping your name keeps the suggestion")
        naming.picked = "voice"
        XCTAssertEqual(naming.category, "voice")

        naming.answer?.group = nil
        XCTAssertNil(naming.category, "a plugin from before categories")
        let known = HermesKeyCheck(label: "11 Labs", name: "ELEVENLABS_API_KEY", title: "ElevenLabs",
                                   match: .init(name: "ELEVENLABS_API_KEY", label: "ElevenLabs"), group: "voice")
        XCTAssertNil(KeyNaming(label: "11 Labs", answer: known).category, "Hermes' own has its place")
        let odd = HermesKeyCheck(label: "Acme", name: "ACME_API_KEY", title: "Acme", group: "something new")
        XCTAssertEqual(KeyNaming(label: "Acme", answer: odd).category, "own")
        XCTAssertEqual(KeysList.categories.map(\.title), ["Models", "Voice and Calls", "Tools", "Your Own"])
    }

    func testTheCategoryIsSentWithTheKeyAndAKeyNobodyHasIsStillDropped() async throws {
        host.keysChecks["acme"] = ("ACME_API_KEY", "Acme", nil)
        host.keysGroups["acme"] = "tools"
        let (gateway, model) = try await unlocked()
        await model.checkName("acme")
        XCTAssertEqual(model.checked("acme")?.group, "tools")

        try await model.save("ACME_API_KEY", value: value, for: ["default"], label: "Acme", group: "tools")
        XCTAssertEqual(sent("keys.set").last?["group"] as? String, "tools")
        XCTAssertEqual(model.key("ACME_API_KEY")?.group, "tools")
        XCTAssertEqual(model.key("ACME_API_KEY")?.isOwn, true)
        let listed = try XCTUnwrap(model.key("ACME_API_KEY"))
        XCTAssertEqual(KeysText.who(listed, agent: nil, agents: model.agents, name: { $0 }), "Added by you · default only")
        try await model.remove("ACME_API_KEY", from: ["default"])
        XCTAssertNil(model.key("ACME_API_KEY"), "gone, though it wasn't listed under Your Own")

        _ = try await gateway.setKey("OPENROUTER_API_KEY", value: value, for: ["default"])
        XCTAssertNil(sent("keys.set").last?["group"], "left out when there's none")
    }

    // MARK: - For every agent

    func testEveryAgentIsTickedExceptForAChatAppToken() {
        let agents = ["default", "scout"]
        let key = HermesKey(name: "ACME_API_KEY", label: "Acme", group: "tools",
                            agents: [HermesKeyAgent(profile_id: "scout")])
        XCTAssertEqual(KeysList.ticked(key, agents: agents), Set(agents), "not only the one that has it")
        XCTAssertEqual(KeysList.ticked(nil, agents: agents), Set(agents), "a new one of your own")
        var bot = HermesKey(name: "TELEGRAM_BOT_TOKEN", label: "Telegram", group: "chat_apps", one_agent: true,
                            agents: [HermesKeyAgent(profile_id: "scout")])
        XCTAssertEqual(KeysList.ticked(bot, agents: agents), ["scout"])
        bot.agents = []
        XCTAssertEqual(KeysList.ticked(bot, agents: agents), [], "one has to be picked")
        XCTAssertEqual(KeysList.ticked(bot, agents: ["default"]), ["default"])

        XCTAssertEqual(KeysText.whoCan(["Lauren", "Atlas"], of: 2), "All agents")
        XCTAssertEqual(KeysText.whoCan(["Atlas"], of: 2), "Atlas")
        XCTAssertEqual(KeysText.whoCan(["Lauren", "Atlas"], of: 3), "2 of 3 agents")
        XCTAssertEqual(KeysText.whoCan([], of: 3), "Nobody")
        XCTAssertEqual(KeysText.replaceTitle(KeysText.whom(["Lauren", "Atlas"], of: 2)), "Replace it for every agent?")
        XCTAssertEqual(KeysText.replaceTitle(KeysText.whom(["Atlas"], of: 2)), "Replace it for Atlas?")

        XCTAssertEqual(KeysText.removeTitle("Acme", from: []), "Remove Acme?")
        XCTAssertEqual(KeysText.removeTitle("Telegram", from: ["Atlas"]), "Remove Telegram from Atlas?")
        XCTAssertTrue(KeysText.removing(signedIn: [], stays: [], everyone: true).hasPrefix("This removes it for every agent."))
        XCTAssertFalse(KeysText.removing(signedIn: [], stays: ["Atlas"]).contains("every agent"))
    }

    // MARK: - Give to All Agents

    func testItsOfferedOnlyWhenSomeHaveTheSameKeyAndOthersDont() {
        let agents = ["default", "scout", "bruce"]
        var key = HermesKey(name: "ACME_API_KEY", label: "Acme", group: "tools", same: true,
                            agents: [HermesKeyAgent(profile_id: "default"),
                                     HermesKeyAgent(profile_id: "scout", set: false, signed_in: true)])
        XCTAssertEqual(KeysList.shareable(key, among: agents), ["scout", "bruce"])
        XCTAssertEqual(KeysList.shareable(key, among: ["default"]), [], "everyone has it")
        key.same = false
        XCTAssertEqual(KeysList.shareable(key, among: agents), [], "which one would they get?")
        key.same = true
        key.group = "chat_apps"
        XCTAssertEqual(KeysList.shareable(key, among: agents), [], "one bot, one agent")
        key.group = "skills"
        XCTAssertEqual(KeysList.shareable(key, among: agents), [], "added one agent at a time")
        key.group = "own"
        key.agents = []
        XCTAssertEqual(KeysList.shareable(key, among: agents), [], "nobody to copy from")
        key.agents = [HermesKeyAgent(profile_id: "default", from: "password_manager")]
        XCTAssertEqual(KeysList.shareable(key, among: agents), [], "not in a key file")
        XCTAssertEqual(KeysText.giveTitle("Acme", to: ["Atlas", "Scout"]), "Give Acme to Atlas and Scout?")
    }

    func testSharingSendsNoValueAndTheyHaveItAfter() async throws {
        host.keysSaved["ACME_API_KEY"] = ["default": value]
        let (_, model) = try await unlocked()
        let key = try XCTUnwrap(model.key("ACME_API_KEY"))
        XCTAssertEqual(KeysList.shareable(key, among: model.agents), ["coder"])

        let change = try await model.share("ACME_API_KEY", with: ["coder"])
        XCTAssertEqual(sent("keys.share").count, 1)
        XCTAssertEqual(sent("keys.share").first?.keys.sorted(), ["agents", "name"])
        XCTAssertEqual(sent("keys.share").first?["agents"] as? [String], ["coder"])
        XCTAssertNil(host.received(type: "keys.share").first?["profile_id"])
        XCTAssertEqual(change.changed, ["coder"])
        let after = try XCTUnwrap(model.key("ACME_API_KEY"))
        XCTAssertEqual(KeysList.holders(after, among: model.agents), ["default", "coder"])
        XCTAssertEqual(KeysList.shareable(after, among: model.agents), [])

        model.lock()
        do {
            _ = try await model.share("ACME_API_KEY", with: ["coder"])
            XCTFail("locked")
        } catch is KeysModel.Locked {}
        XCTAssertEqual(sent("keys.share").count, 1)
    }
}

private final class LetsIn: VaultAuthenticating {
    func unlock(reason: String) async -> VaultUnlock { .unlocked }
    func cancel() {}
}

@MainActor
private final class NoCover: VaultCovering {
    func show() {}
    func hide() {}
}
