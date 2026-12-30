import XCTest
@testable import Lekora

/// Setup (docs/setup-wizard.md): which page comes when, what's kept, and what it says.
@MainActor
final class SetupWizardTests: XCTestCase {
    private var host: FakeHost!
    private var store: InMemoryCredentialStore!

    override func setUp() async throws {
        host = try FakeHost()
        host.profiles = [["profile_id": "atlas", "name": "Atlas", "avatar": "sparkles"],
                         ["profile_id": "nova", "name": "Nova", "avatar": "star"]]
        host.hasSetup = true
        host.setupAgents = [agent("atlas", "Atlas"), agent("nova", "Nova")]
        host.setupProviders = [
            ["id": "maker", "name": "Maker", "how": "key", "key_name": "MAKER_API_KEY", "url": "https://maker.example.com/keys",
             "popular": true, "ready": false],
            ["id": "club", "name": "Club", "how": "sign_in", "popular": true, "ready": false],
            ["id": "custom", "name": "On Your Own Computer", "how": "address", "popular": false, "ready": false],
            ["id": "odd", "name": "Odd", "how": "something new", "popular": false, "ready": false],
        ]
        try await host.start()
        store = InMemoryCredentialStore()
    }

    override func tearDown() async throws {
        host.stop()
        host = nil
    }

    private func agent(_ id: String, _ name: String, _ state: String = "none", provider: String = "", model: String = "") -> [String: String] {
        ["profile_id": id, "name": name, "state": state, "provider": provider, "provider_name": provider.capitalized, "model": model]
    }

    private func paired(own: SetupOwnAddress? = nil, endpoints: [String]? = nil) async -> GatewayClient {
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        gateway.ownAddress = own
        await gateway.pairAndConnect(pairingToken: host.validPairingToken, instanceId: host.instanceId,
                                     candidateEndpoints: endpoints ?? [host.endpoint])
        _ = await waitUntil { gateway.isOnline }
        return gateway
    }

    private func provider(_ id: String, _ model: SetupModel) async throws -> SetupProvider {
        if model.providers == nil { await model.loadProviders() }
        return try XCTUnwrap(model.providers?.first { $0.id == id })
    }

    // MARK: Pages before pairing

    func testEachWayHasItsPages() {
        func pages(_ way: SetupWay, from start: SetupPage) -> [SetupPage] {
            var pages = [start]
            while let next = pages.last?.next(way) { pages.append(next) }
            return pages
        }
        XCTAssertEqual(pages(.tailscale, from: .welcome), [.welcome, .connection, .tailscale, .addLekora, .scan])
        XCTAssertEqual(pages(.wifi, from: .welcome), [.welcome, .connection, .addLekora, .scan])
        XCTAssertEqual(pages(.own, from: .welcome), [.welcome, .connection, .ownAddress, .addLekora, .scan])
        XCTAssertEqual(SetupPage.root(adding: false), .welcome)
        XCTAssertEqual(SetupPage.root(adding: true), .connection, "another instance needs no welcome")
        XCTAssertEqual(SetupPage.start(hasReason: true), [.scan])
        XCTAssertEqual(SetupPage.start(hasReason: false), [])
    }

    func testTheStepsCountUp() {
        XCTAssertEqual([SetupPage.welcome, .connection, .tailscale, .addLekora, .scan].map { $0.step(adding: false).number }, [1, 2, 3, 4, 5])
        XCTAssertEqual([SetupPage.connection, .ownAddress, .addLekora, .scan].map { $0.step(adding: true).number }, [1, 2, 3, 4])
        XCTAssertEqual(SetupPage.scan.step(adding: false).of, 6)
        XCTAssertEqual(SetupPage.scan.step(adding: true).of, 5)
    }

    // MARK: Pages after pairing

    func testWhatCheckingFinds() {
        func made(_ id: String, _ state: String, _ model: String = "m") -> SetupAgent {
            SetupAgent(profile_id: id, name: id, state: state, provider: "p", provider_name: "P", model: model)
        }
        XCTAssertEqual(SetupFinding.of([]), .none)
        XCTAssertEqual(SetupFinding.of([made("a", "none")]), .none)
        XCTAssertEqual(SetupFinding.of([made("a", "none"), made("b", "no_key")]), .needsProvider(made("b", "no_key")))
        let mixed = SetupFinding.of([made("a", "ready"), made("b", "ready", "other"), made("c", "ready"), made("d", "none")])
        XCTAssertEqual(mixed, .found([
            SetupModelGroup(provider: "p", model: "m", agents: [made("a", "ready"), made("c", "ready")]),
            SetupModelGroup(provider: "p", model: "other", agents: [made("b", "ready", "other")]),
        ], missing: [made("d", "none")]))
        XCTAssertEqual(made("a", "a new word").readiness, .none, "not known isn't ready")
    }

    func testWhomAModelIsFor() {
        func made(_ id: String, _ state: String) -> SetupAgent { SetupAgent(profile_id: id, name: id, state: state) }
        XCTAssertEqual(SetupTargets.of([made("a", "ready"), made("b", "none"), made("c", "no_key")]), ["b", "c"])
        XCTAssertEqual(SetupTargets.of([made("a", "ready"), made("b", "ready")], changing: ["b"]), ["b"])
        XCTAssertEqual(SetupTargets.of([made("a", "ready"), made("b", "ready")]), ["a", "b"])
    }

    func testProvidersAreFoundByTheNamesPeopleKnow() {
        let all = [("custom", "On Your Own Computer"), ("ollama-cloud", "Ollama Cloud"), ("anthropic", "Anthropic"), ("xai", "xAI"),
                   ("deepseek", "DeepSeek")].map { SetupProvider(id: $0.0, name: $0.1, how: "key") }
        func found(_ words: String) -> [String] { SetupWords.matching(all, words).map(\.id) }
        XCTAssertEqual(found("ollama"), ["custom", "ollama-cloud"])
        XCTAssertEqual(found("LM Studio"), ["custom"])
        XCTAssertEqual(found("Claude"), ["anthropic"])
        XCTAssertEqual(found("grok"), ["xai"])
        XCTAssertEqual(found(""), all.map(\.id))
    }

    func testWhereAProviderLeads() {
        func made(_ how: String, ready: Bool) -> SetupProvider { SetupProvider(id: "x", name: "X", how: how, ready: ready) }
        for (how, step) in [("key", SetupStep.key(made("key", ready: false))), ("sign_in", .signIn(made("sign_in", ready: false))),
                            ("address", .address(made("address", ready: false))), ("terminal", .terminal(made("terminal", ready: false))),
                            ("odd", .terminal(made("odd", ready: false)))] {
            XCTAssertEqual(SetupStep.chosen(made(how, ready: false)), step)
        }
        XCTAssertEqual(SetupStep.chosen(made("key", ready: true)), .models(made("key", ready: true)), "its key isn't asked for again")
        XCTAssertEqual(SetupStep.chosen(made("address", ready: true)), .address(made("address", ready: true)),
                       "saving its model needs the address")
    }

    // MARK: What's kept

    func testAPhonePairedBeforeSetupHadPagesNeverSeesThem() throws {
        let host = SavedHost(instanceId: "i", instanceName: "Pi", deviceId: "d", deviceToken: "t", endpoints: ["wss://pi:1"])
        try host.save(to: store)
        let read = try XCTUnwrap(SavedHost.load(instanceId: "i", from: store))
        XCTAssertNil(read.setupDone)
        XCTAssertFalse(read.isSettingUp)
        XCTAssertNil(read.ownEndpoint)
        XCTAssertFalse(GatewayClient(keychain: store, requireTLS: false).isSettingUp)
    }

    func testSetupIsRememberedAndForgottenWithItsInstance() throws {
        var host = SavedHost(instanceId: "i", instanceName: "Pi", deviceId: "d", deviceToken: "t", endpoints: ["wss://pi:1"],
                             setupDone: false, ownEndpoint: "wss://mine:1")
        try host.save(to: store)
        XCTAssertEqual(SavedHost.load(instanceId: "i", from: store), host)
        XCTAssertTrue(host.isSettingUp)
        host.setupDone = true
        try host.saveSetupDone(to: store)
        XCTAssertEqual(SavedHost.load(instanceId: "i", from: store), host)
        try SavedHost.clear(instanceId: "i", from: store)
        XCTAssertNil(try store.get(key: "host.i.setup_done"))
        XCTAssertNil(try store.get(key: "host.i.own_endpoint"))
    }

    func testClosingLekoraComesBackToSetupUntilItsDone() async throws {
        let gateway = await paired()
        XCTAssertTrue(gateway.hasSetup)
        XCTAssertTrue(gateway.isSettingUp)
        let again = GatewayClient(keychain: store, requireTLS: false)
        XCTAssertTrue(again.isSettingUp, "closed halfway")
        XCTAssertEqual(again.setupPages.path, [], "at Checking")
        gateway.finishSetup()
        XCTAssertFalse(gateway.isSettingUp)
        XCTAssertFalse(GatewayClient(keychain: store, requireTLS: false).isSettingUp)
    }

    func testAnOlderPluginSkipsThePages() async throws {
        host.hasSetup = false
        let gateway = await paired()
        XCTAssertFalse(gateway.hasSetup)
        XCTAssertFalse(gateway.isSettingUp)
        XCTAssertEqual(SavedHost.load(instanceId: host.instanceId, from: store)?.setupDone, true)
        XCTAssertTrue(gateway.needsProfileChoice, "straight to its agents")
    }

    /// Nothing answered: the same code can be tried again, however it came. It's gone once it paired.
    func testACodeNothingAnsweredCanBeTriedAgain() async throws {
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        func code(_ endpoint: String) -> String {
            "lekora-pair://pair?token=\(host.validPairingToken)&instance_id=\(host.instanceId)&endpoints=\(endpoint)"
        }
        let mistyped = GatewayClient(keychain: store, requireTLS: false)
        mistyped.handlePairingPayload("hello")
        XCTAssertNil(mistyped.triedCode, "not a code")
        let away = code("ws://127.0.0.1:1")
        gateway.handlePairingPayload(away)
        let failed = await waitUntil(timeout: 20) { if case .error = gateway.state { return true } else { return false } }
        XCTAssertTrue(failed)
        XCTAssertEqual(gateway.triedCode, away)
        guard case .error(let reason) = gateway.state else { return XCTFail("\(gateway.state)") }
        XCTAssertEqual(SetupWords.problem(reason).kind, .unreachable)

        gateway.handlePairingPayload(code(host.endpoint))
        let online = await waitUntil { gateway.isOnline }
        XCTAssertTrue(online)
        XCTAssertNil(gateway.triedCode)
    }

    // MARK: Your own address

    func testAnAddressIsReadForgivingly() throws {
        func read(_ address: String, _ port: String = "") throws -> String {
            let own = try SetupOwnAddress(address: address, port: port)
            return "\(own.host) \(own.port.map(String.init) ?? "-")"
        }
        XCTAssertEqual(try read(" nas.example.com "), "nas.example.com -")
        XCTAssertEqual(try read("https://NAS.example.com:8443/path?x=1"), "nas.example.com 8443")
        XCTAssertEqual(try read("192.168.1.20", "9000"), "192.168.1.20 9000")
        XCTAssertEqual(try read("nas:8443", "9000"), "nas 9000", "the port field wins")
        XCTAssertEqual(try read("[fd00::1]:8443"), "fd00::1 8443")
        XCTAssertEqual(try read("fd00::1"), "fd00::1 -")
        for (address, port, problem) in [("", "", SetupOwnAddress.Problem.empty), ("https://", "", .empty), ("my server", "", .address),
                                         ("nas..com", "", .address), ("nas", "0", .port), ("nas", "70000", .port), ("nas", "12a", .port)] {
            XCTAssertThrowsError(try SetupOwnAddress(address: address, port: port)) { XCTAssertEqual($0 as? SetupOwnAddress.Problem, problem) }
        }
    }

    func testAnAddressTakesItsPortFromTheCode() throws {
        let code = ["ws://10.0.0.2:1", "wss://10.0.0.2:8765/ws"]
        XCTAssertEqual(try SetupOwnAddress(address: "nas.example.com").endpoint(like: code), "wss://nas.example.com:8765/ws")
        XCTAssertEqual(try SetupOwnAddress(address: "nas.example.com", port: "443").endpoint(like: code), "wss://nas.example.com:443/ws")
        XCTAssertEqual(try SetupOwnAddress(address: "fd00::1").endpoint(like: code), "wss://[fd00::1]:8765/ws")
        XCTAssertNil(try SetupOwnAddress(address: "nas").endpoint(like: []))
    }

    /// The code's own address isn't reachable; the typed one is, and it stays when the instance sends its own list.
    func testYourOwnAddressIsTriedAndKept() async throws {
        host.helloEndpoints = ["ws://10.255.255.1:9"]
        let port = try XCTUnwrap(URL(string: host.endpoint)?.port)
        let gateway = await paired(own: try SetupOwnAddress(address: "127.0.0.1"), endpoints: ["ws://localhost.invalid:\(port)"])
        XCTAssertTrue(gateway.isOnline)
        let own = "ws://127.0.0.1:\(port)"
        XCTAssertEqual(gateway.savedHost?.ownEndpoint, own)
        XCTAssertEqual(gateway.savedHost?.endpoints.first, own, "tried first")
        XCTAssertTrue(gateway.savedHost?.endpoints.contains("ws://10.255.255.1:9") ?? false, "with the instance's own")
        XCTAssertEqual(SavedHost.load(instanceId: host.instanceId, from: store)?.ownEndpoint, own)
        // Pairing the same instance again keeps it.
        let again = await paired()
        XCTAssertEqual(again.savedHost?.ownEndpoint, own)
    }

    // MARK: What the instance says (protocol.md §38)

    func testTheAnswersAreRead() throws {
        func read<T: Decodable>(_ type: T.Type, _ json: String) throws -> T { try JSONDecoder().decode(type, from: Data(json.utf8)) }
        let status = try read(SetupStatus.self, """
        {"hermes": "1.1.0", "plugin": "1.4.0", "agents": [{"profile_id": "a", "name": "", "state": "ready", "provider": "anthropic",
         "provider_name": "Anthropic", "model": "claude-sonnet-5-5"}, {"profile_id": "b", "name": "B", "state": "none"}],
         "extras": [{"id": "voices", "on": true, "by": ["OpenAI"]}, {"id": "later", "on": false}]}
        """)
        XCTAssertEqual(status.agents.map(\.name), ["a", "B"])
        XCTAssertEqual(status.agents.map(\.readiness), [.ready, .none])
        XCTAssertNil(status.extras.flatMap { SetupWords.extra($0[1].id) }, "one this app doesn't know isn't shown")
        let providers = try read(SetupProvidersResult.self, #"{"providers": [{"id": "x", "name": "X", "how": "terminal"}]}"#)
        XCTAssertFalse(providers.providers[0].isReady)
        let server = try read(SetupAddressResult.self, #"{"address": "http://a/v1", "models": ["llama3", {"id": "q", "name": "Q", "recommended": true}]}"#)
        XCTAssertEqual(server.models, [SetupModelChoice(id: "llama3"), SetupModelChoice(id: "q", name: "Q", recommended: true)])
        let test = try read(SetupTestResult.self, #"{"ok": false, "seconds": 1.0, "problem": "credit"}"#)
        XCTAssertEqual(test.problem, "credit")
        XCTAssertNil(try read(SetupKeyResult.self, #"{"checked": false}"#).restart)
    }

    func testAKeyIsNeverPrinted() {
        let request = SetupKeyRequest(provider: "maker", value: "made-up-value", agents: ["a"])
        let address = SetupAddressRequest(address: "http://made-up-value")
        let choose = SetupChooseRequest(provider: "custom", model: "m", agents: ["a"], address: "http://made-up-value")
        for printed in ["\(request)", String(reflecting: request), "\(address)", String(reflecting: address), "\(choose)", String(reflecting: choose)] {
            XCTAssertFalse(printed.contains("made-up"), printed)
        }
        var dumped = ""
        dump(request, to: &dumped)
        XCTAssertFalse(dumped.contains("made-up"))
    }

    func testOnlySecurePagesOpen() {
        XCTAssertEqual(SetupLinks.safe("https://example.com/keys")?.absoluteString, "https://example.com/keys")
        for link in ["http://example.com", "javascript:alert(1)", "tel:123", "lekora-pair://x", "https://", "https://name:word@example.com", "", nil] {
            XCTAssertNil(SetupLinks.safe(link), link ?? "nil")
        }
    }

    // MARK: Choosing

    func testAKeyThenAModelThenItsAnswer() async throws {
        let gateway = await paired()
        let model = gateway.setupPages
        await model.loadStatus()
        XCTAssertEqual(model.finding, SetupFinding.none)
        model.chooseProvider()
        XCTAssertEqual(model.targets, ["atlas", "nova"])
        let maker = try await provider("maker", model)
        model.open(maker)
        XCTAssertEqual(model.path, [.providers, .key(maker)])

        let went = await model.saveKey("made-up-value", for: maker)
        XCTAssertNil(went)
        XCTAssertNil(model.note)
        guard case .models(let ready)? = model.path.last else { return XCTFail("on to its models") }
        XCTAssertEqual(model.path.count, 2, "Back goes to the list, not to the key")
        XCTAssertTrue(ready.isReady)
        let sent = try XCTUnwrap(host.received(type: "setup.key").first?["data"] as? [String: Any])
        XCTAssertEqual(sent["agents"] as? [String], ["atlas", "nova"])
        XCTAssertNil(host.received(type: "setup.key").first?["profile_id"] as? String)

        let models = try await model.models(of: ready)
        XCTAssertEqual(model.firstChoice(of: models, from: ready), "maker/two", "the recommended one")
        await model.use("maker/two", of: ready)
        XCTAssertEqual(model.work, .answered(2.1))
        XCTAssertEqual(model.agents.map(\.readiness), [.ready, .ready])
        XCTAssertEqual(gateway.setupAgents["nova"]?.model, "maker/two", "the card in its chat goes")
        XCTAssertNil((host.received(type: "setup.choose").first?["data"] as? [String: Any])?["address"])
        model.showExtras()
        XCTAssertEqual(model.path, [.extras])
        XCTAssertEqual(model.work, .idle)
    }

    /// Saving a key can turn an agent ready with Hermes' example model, before anyone chose one.
    func testTheAgentsWithoutAModelAreKeptFromBeforeTheKey() async throws {
        host.setupAgents = [agent("atlas", "Atlas", "ready", provider: "club", model: "club/one"), agent("nova", "Nova")]
        let gateway = await paired()
        let model = gateway.setupPages
        await model.loadStatus()
        model.chooseProvider()
        XCTAssertEqual(model.targets, ["nova"])
        let maker = try await provider("maker", model)
        host.setupAgents[1] = agent("nova", "Nova", "ready", provider: "maker", model: "maker/example")
        _ = await model.saveKey("made-up-value", for: maker)
        await model.loadStatus()
        await model.use("maker/two", of: maker)
        XCTAssertEqual((host.received(type: "setup.choose").first?["data"] as? [String: Any])?["agents"] as? [String], ["nova"])
    }

    func testAModelSavedForNobodyIsAFailure() async throws {
        host.setupChooseFails = [["profile_id": "atlas", "reason": "Its settings changed just now"], ["profile_id": "nova", "reason": "x"]]
        let gateway = await paired()
        let model = gateway.setupPages
        await model.loadStatus()
        model.chooseProvider()
        await model.use("maker/two", of: try await provider("maker", model))
        guard case .failed(let problem) = model.work else { return XCTFail("nothing was saved") }
        XCTAssertEqual(problem.words, "Couldn't set it for Atlas and Nova. Its settings changed just now.")
        XCTAssertTrue(host.received(type: "setup.test").isEmpty)
    }

    func testARefusedKeyStaysOnItsPage() async throws {
        let gateway = await paired()
        let model = gateway.setupPages
        await model.loadStatus()
        model.chooseProvider()
        let maker = try await provider("maker", model)
        model.open(maker)
        host.setupRefusals["setup.key"] = ("SETUP_KEY_REFUSED", "Maker didn't accept that key.")
        let went = await model.saveKey("made-up-value", for: maker)
        XCTAssertEqual(went, SetupWords.keyRefused("Maker"))
        XCTAssertEqual(model.path.last, .key(maker))

        host.setupKeyAnswer = ["checked": false, "failed": ["nova"], "restart": [String]()]
        let second = await model.saveKey("made-up-value", for: maker)
        XCTAssertNil(second)
        XCTAssertEqual(model.note, SetupWords.keyUnchecked + " " + SetupWords.notFor(["Nova"]))
    }

    func testAKeyThatNeedsARestartIsTestedAfterIt() async throws {
        host.restartBoot = "first"
        host.setupKeyAnswer = ["checked": true, "failed": [String](), "restart": ["atlas"]]
        let gateway = await paired()
        let model = gateway.setupPages
        await model.loadStatus()
        model.chooseProvider()
        let maker = try await provider("maker", model)
        _ = await model.saveKey("made-up-value", for: maker)
        await model.use("maker/two", of: maker)
        XCTAssertEqual(model.work, .needsRestart)
        XCTAssertTrue(host.received(type: "setup.test").isEmpty)
        host.restartBoot = "second"
        host.dropConnections()
        _ = await waitUntil { gateway.state == .disconnected }
        await gateway.resumeSavedSession()
        _ = await waitUntil { model.work == .answered(2.1) }
        XCTAssertEqual(model.work, .answered(2.1))
    }

    func testATestThatFailsSaysWhatToDo() async throws {
        host.setupAgents = [agent("atlas", "Atlas", "ready", provider: "maker", model: "maker/one"),
                            agent("nova", "Nova", "ready", provider: "maker", model: "maker/one")]
        host.setupTests = [["ok": false, "seconds": 0.4, "problem": "credit", "reason": "Your Maker account is out of credit"], ["ok": true, "seconds": 1.0]]
        let gateway = await paired()
        let model = gateway.setupPages
        await model.loadStatus()
        await model.test(["atlas"])
        guard case .failed(let problem) = model.work else { return XCTFail("it didn't answer") }
        XCTAssertEqual(problem.title, "No Credit Left")
        XCTAssertEqual(problem.words, "Your Maker account is out of credit.")
        XCTAssertEqual(problem.next, .tryAgain)
        await model.testAgain()
        XCTAssertEqual(model.work, .answered(1.0))
        // Use Something Else: for the agents that shared it.
        model.chooseProvider(changing: ["atlas", "nova"])
        XCTAssertEqual(model.targets, ["atlas", "nova"])
        XCTAssertEqual(model.work, .idle)
    }

    func testAServerOfYourOwnIsSavedWithItsAddress() async throws {
        let gateway = await paired()
        let model = gateway.setupPages
        await model.loadStatus()
        model.chooseProvider()
        let server = try await provider("custom", model)
        model.open(server)
        host.setupRefusals["setup.address"] = ("SETUP_UNREACHABLE", "Nothing answered at that address")
        let went = await model.connectServer("localhost:11434", for: server)
        XCTAssertEqual(went, "Nothing answered at that address.")
        let again = await model.connectServer("localhost:11434", for: server)
        XCTAssertNil(again)
        let models = try await model.models(of: server)
        XCTAssertEqual(models.count, 2)
        XCTAssertTrue(host.received(type: "setup.models").isEmpty, "it said them already")
        await model.use("maker/one", of: server)
        let sent = host.received(type: "setup.choose").first?["data"] as? [String: Any]
        XCTAssertEqual(sent?["address"] as? String, "http://localhost:11434/v1", "as it answered, not as typed")
    }

    func testTheCardInAChatIsAskedForOnceItIsReady() async throws {
        host.setupAgents = [agent("atlas", "Atlas", "ready", provider: "maker", model: "maker/one"), agent("nova", "Nova")]
        let gateway = await paired()
        await gateway.loadSetupAgent("atlas")
        await gateway.loadSetupAgent("atlas")
        XCTAssertEqual(host.received(type: "setup.status").count, 1, "ready: not asked again")
        XCTAssertEqual(gateway.setupAgents["nova"]?.readiness, SetupAgent.Readiness.none)
        await gateway.loadSetupAgent("nova")
        XCTAssertEqual(host.received(type: "setup.status").count, 2, "it could be ready by now")

        // Hermes started again, and its model is gone.
        host.setupAgents[0] = agent("atlas", "Atlas")
        host.dropConnections()
        _ = await waitUntil { !gateway.isOnline }
        await gateway.resumeSavedSession()
        _ = await waitUntil { gateway.isOnline }
        await gateway.loadSetupAgent("atlas")
        XCTAssertEqual(gateway.setupAgents["atlas"]?.readiness, SetupAgent.Readiness.none)
    }

    func testAnOlderPluginIsNeverAsked() async throws {
        host.hasSetup = false
        let gateway = await paired()
        await gateway.loadSetupAgent("atlas")
        XCTAssertTrue(host.received(type: "setup.status").isEmpty)
    }

    // MARK: Words

    func testTheCommandsAreTheRightOnes() {
        XCTAssertEqual(SetupWords.installCommand, "hermes plugins install howephillip/lekora#plugin/lekora --enable && hermes lekora pair")
        XCTAssertEqual(SetupWords.pairCommand, "hermes lekora pair")
        XCTAssertEqual(SetupWords.updateCommand, "hermes plugins update lekora-platform && hermes gateway restart")
        XCTAssertFalse(PairingLink.ParseError.notEncrypted.errorDescription?.contains("install") ?? true)
    }

    func testACommandNeverBreaksInsideAWord() {
        let command = SetupWords.installCommand
        for columns in [1, 20, 32, 40, 200] {
            let lines = SetupCommandLines.lines(command, columns: columns)
            XCTAssertEqual(lines.joined(separator: " "), command, "nothing is lost")
            XCTAssertTrue(lines.allSatisfy { $0.count <= max(columns, SetupCommandLines.longestWord(command)) })
        }
        XCTAssertEqual(SetupCommandLines.lines(command, columns: 200).count, 1)
        // Too narrow for its longest word: smaller, so it still fits.
        let size = SetupCommandLines.size(command, wanted: 28, width: 260, advance: 0.6)
        XCTAssertLessThan(size, 28)
        XCTAssertGreaterThanOrEqual(SetupCommandLines.columns(width: 260, size: size, advance: 0.6), SetupCommandLines.longestWord(command))
        XCTAssertEqual(SetupCommandLines.size("hermes lekora pair", wanted: 16, width: 260, advance: 0.6), 16)
    }

    func testAModelIsCalledByItsName() {
        for (id, name) in [("anthropic/claude-sonnet-5-5", "Claude Sonnet 5.5"), ("gpt-5.5-mini", "GPT\u{2011}5.5 Mini"),
                           ("meta-llama/llama-4-70b", "Llama 4 70B"), ("deepseek/deepseek-v4", "DeepSeek V4"), ("hermes-4", "Hermes 4")] {
            XCTAssertEqual(SetupWords.model(id), name)
        }
    }

    func testEveryProblemOfATestHasAnAnswer() {
        XCTAssertEqual(SetupWords.test("key", reason: nil, provider: "Maker").next, .newKey)
        XCTAssertEqual(SetupWords.test("model", reason: nil, provider: "Maker").next, .anotherModel)
        for problem in ["credit", "busy", "unreachable", "other", "a new one", nil] {
            let said = SetupWords.test(problem, reason: "", provider: "")
            XCTAssertEqual(said.next, .tryAgain)
            XCTAssertTrue(said.words.hasSuffix("."))
        }
    }

    func testNothingSoundsTechnical() {
        var said = [SetupWords.installExpect, SetupWords.localNetwork, SetupWords.noModel, SetupWords.finishWithout, SetupWords.keptOnHermes,
                    SetupWords.keyLost, SetupWords.keyRefused("Maker"), SetupWords.keyUnchecked, SetupWords.codeLasts(900), SetupWords.codeLasts(nil)]
        for id in ["voices", "live_calls", "pictures"] { said.append(SetupWords.extra(id)?.without ?? "") }
        for problem in ["key", "credit", "model", "busy", "unreachable", "other"] {
            let words = SetupWords.test(problem, reason: nil, provider: "Maker")
            said += [words.title, words.words]
        }
        for words in said {
            XCTAssertFalse(words.isEmpty)
            for never in ["endpoint", "token", "oauth", "llm", "vpn", "\u{2014}"] {
                XCTAssertFalse(words.lowercased().contains(never), "\(never) in: \(words)")
            }
        }
    }

    func testHowItIsConnected() {
        XCTAssertEqual(SetupWords.connected(via: "wss://100.70.1.2:1", own: nil), "Through Tailscale")
        XCTAssertEqual(SetupWords.connected(via: "wss://nas.example.com:1", own: "wss://nas.example.com:1"), "Through your own address")
        XCTAssertEqual(SetupWords.connected(via: "wss://127.0.0.1:1", own: nil), "On this device")
    }
}
