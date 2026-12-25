import XCTest
@testable import Lekora

/// MCP servers (docs/mcp.md): what the pages show first and say.
final class McpTests: XCTestCase {
    private func server(_ name: String, _ agents: [(String, on: Bool, signedIn: Bool?)], description: String = "", source: String = "catalog",
                        url: String? = "https://mcp.example.com/mcp", command: String? = nil) -> McpServer {
        McpServer(name: name, description: description, source: source, kind: url == nil ? "command" : "url", url: url, command: command,
                  auth: "none", agents: agents.map { McpServer.Agent(profile_id: $0.0, enabled: $0.on, tools: "all", signed_in: $0.signedIn) })
    }

    // MARK: - The list

    func testWhatNeedsYouComesFirstThenWhatsOff() {
        let servers = [server("zapier", [("a", true, nil)]), server("figma", [("a", false, nil), ("b", false, nil)]),
                       server("linear", [("a", true, true), ("b", true, false)]), server("asana", [("a", true, nil), ("b", false, nil)])]
        let groups = McpList.groups(servers)
        XCTAssertEqual(groups.map(\.state), [.needsSignIn, .on, .off])
        XCTAssertEqual(groups.map { $0.servers.map(\.name) }, [["linear"], ["asana", "zapier"], ["figma"]])
        XCTAssertEqual(McpList.needing(servers[2]), ["b"])
    }

    func testNobodyWaitsForASignInWhereItsOff() {
        let off = server("linear", [("a", false, false)])
        XCTAssertEqual(McpList.needing(off), [])
        XCTAssertEqual(McpList.state(off), .off)
        XCTAssertEqual(LKMcpText.access(off.agents[0]), "Off, not signed in")
    }

    func testOneAgentsOwnView() {
        let servers = [server("linear", [("a", true, true), ("b", true, false)]), server("figma", [("a", true, nil), ("b", false, nil)]),
                       server("notion", [("a", true, nil)])]
        XCTAssertEqual(McpList.groups(servers, only: "a").map(\.state), [.on])
        XCTAssertEqual(McpList.groups(servers, only: "b").map(\.state), [.needsSignIn, .off])
        XCTAssertEqual(McpList.counts(servers), ["a": 3, "b": 2])
    }

    func testSearchLooksAtNameWhatItIsAndWhereItsFrom() {
        let servers = [server("paypal", [("a", true, nil)], description: "Invoices and payments"),
                       server("weather", [("a", true, nil)], description: "Forecasts", source: "registry")]
        XCTAssertEqual(McpList.groups(servers, query: "pay invoice").flatMap(\.servers).map(\.name), ["paypal"])
        XCTAssertEqual(McpList.groups(servers, query: "public registry").flatMap(\.servers).map(\.name), ["weather"])
        XCTAssertTrue(McpList.groups(servers, query: "golf").isEmpty)
    }

    func testTheTestUsesAnAgentThatCan() {
        XCTAssertEqual(McpList.tester(server("x", [("off", false, true), ("out", true, false), ("in", true, true)])), "in")
        XCTAssertEqual(McpList.tester(server("x", [("off", false, nil), ("out", true, false)])), "out")
        XCTAssertEqual(McpList.tester(server("x", [("off", false, nil)])), "off")
        XCTAssertNil(McpList.tester(server("x", [])))
    }

    func testWhatCantRunGoesLast() {
        func result(_ id: String, _ runnable: Bool, repository: String? = nil, website: String? = nil) -> McpRegistryResult {
            McpRegistryResult(id: id, name: id, title: id, description: "", version: "1", kind: runnable ? "url" : nil, needs: [],
                              runnable: runnable, reason: nil, website: website, repository: repository)
        }
        XCTAssertEqual(McpList.usableFirst([result("a", false), result("b", true), result("c", false), result("d", true)]).map(\.id), ["b", "d", "a", "c"])
        XCTAssertEqual(McpForm.page(result("a", true, repository: "https://github.com/acme/a"))?.host(), "github.com")
        XCTAssertEqual(McpForm.page(result("a", true, repository: "javascript:alert(1)", website: "https://acme.example"))?.host(), "acme.example")
        XCTAssertNil(McpForm.page(result("a", true, website: "http://acme.example")))
    }

    // MARK: - Words

    func testNamesAsPeopleWriteThem() {
        XCTAssertEqual(LKMcpText.title("linear"), "Linear")
        XCTAssertEqual(LKMcpText.title("my-golf_tools"), "My Golf Tools")
        XCTAssertEqual(LKMcpText.title("paypal"), "PayPal")
        XCTAssertEqual(LKMcpText.title("MyTools"), "MyTools", "written with capitals on purpose")
        XCTAssertEqual(LKMcpText.title("-"), "-")
    }

    func testEveryServerSaysWhatItIs() {
        XCTAssertEqual(LKMcpText.about(server("x", [], description: "Issues")), "Issues")
        XCTAssertEqual(LKMcpText.about(server("x", [])), "Tools from mcp.example.com")
        XCTAssertEqual(LKMcpText.about(server("x", [], url: nil, command: "npx -y my-server --key abc")),
                       "A program on your Hermes instance (npx)", "its arguments stay off the list")
    }

    func testWhoItsWaitingFor() {
        XCTAssertEqual(LKMcpText.signInWords(["Atlas"]), "Atlas can't use it until you sign in to your account.")
        XCTAssertEqual(LKMcpText.signInWords(["Atlas", "Coder"]), "Atlas and Coder can't use it until you sign in. You sign in once for both.")
        XCTAssertTrue(LKMcpText.signInWords(["Atlas", "Coder", "Golf"]).hasPrefix("3 agents can't"))
        XCTAssertEqual(LKMcpText.onWords(server("x", [("a", true, nil), ("b", false, nil)])), "On for 1 of the 2 agents that have it.")
        XCTAssertEqual(LKMcpText.onWords(server("x", [("a", true, nil)])), "On for 1 agent.")
    }

    func testWhichToolsAnAgentHas() {
        func access(_ tools: String) -> String { LKMcpText.access(McpServer.Agent(profile_id: "a", enabled: true, tools: tools, signed_in: nil)) }
        XCTAssertEqual(access("all"), "Can use all its tools")
        XCTAssertEqual(access("1 selected"), "Can use 1 tool")
        XCTAssertEqual(access("2 left out"), "All its tools but 2")
        XCTAssertEqual(LKMcpText.access(nil), "Doesn't have it")
    }

    func testAFailedTestInPlainWords() {
        func words(_ failure: String?, signIn: Bool? = nil) -> String {
            LKMcpText.failure(McpTestResult(ok: false, tools: nil, failure: failure, error: "spawn npx ENOENT", sign_in: signIn))
        }
        XCTAssertEqual(words("server_start_failed"), "It couldn't start on your Hermes instance")
        XCTAssertEqual(words("auth_required", signIn: true), "It needs you to sign in")
        XCTAssertEqual(words(nil), "It didn't answer")
        XCTAssertFalse(words("something_new").contains("ENOENT"), "Hermes' own words are a tap away")
        XCTAssertFalse(LKMcpText.problem(HostError(code: "TIMEOUT", reason: "Your Hermes instance didn't answer in time.")).contains("host"))
        XCTAssertEqual(LKMcpText.problem(HostError(code: "REJECTED", reason: "Refused")), "Refused")
    }

    func testWhatTheCatalogAsksFor() {
        func setup(_ auth: String, _ needs: [McpNeed] = [], preregistered: Bool? = nil) -> String {
            LKMcpText.setup(McpCatalogEntry(name: "x", description: "", auth: auth, needs: needs, preregistered: preregistered, url: nil, installed_for: []))
        }
        XCTAssertEqual(setup("none"), "Nothing to set up")
        XCTAssertEqual(setup("oauth"), "Needs a sign-in")
        XCTAssertEqual(setup("oauth", preregistered: true), "Set up on your Hermes instance")
        XCTAssertEqual(setup("api_key", [McpNeed(name: "K", prompt: "Key", secret: true, required: true, default: nil)]), "Needs a key")
    }

    func testCatalogAndRegistryCards() {
        XCTAssertEqual(LKMcpText.added(3, of: 3), "Added")
        XCTAssertEqual(LKMcpText.added(1, of: 3), "Added for 1 agent")
        XCTAssertEqual(LKMcpText.cantRun("it needs npx, which isn't installed on the Hermes machine"),
                       "Can't run here: it needs npx, which isn't installed on the Hermes instance")
    }

    // MARK: - Adding

    func testHowAddingWent() {
        func outcome(_ added: [String], failed: [String] = [], _ test: McpTestResult? = nil, signedIn: Bool = false) -> McpOutcome {
            McpOutcome(McpChangeResult(name: "x", added: added, failed: failed.map { .init(profile_id: $0, reason: "No") }, test: test), signedIn: signedIn)
        }
        let works = McpTestResult(ok: true, tools: [.init(name: "a", description: "")], failure: nil, error: nil, sign_in: nil)
        let wantsYou = McpTestResult(ok: false, tools: nil, failure: "auth_required", error: nil, sign_in: true)
        let silent = McpTestResult(ok: false, tools: nil, failure: nil, error: "x", sign_in: nil)
        XCTAssertEqual(outcome(["a"], works), .ready(1))
        XCTAssertEqual(outcome(["a"], wantsYou), .signIn)
        XCTAssertEqual(outcome(["a"], wantsYou, signedIn: true), .signedIn)
        XCTAssertEqual(outcome(["a"], failed: ["b"], silent), .noAnswer)
        XCTAssertEqual(outcome(["a"]), .added)
        XCTAssertEqual(outcome([]), .alreadyThere)
        XCTAssertEqual(outcome([], failed: ["a"]), .failed)
    }

    func testAKeyItNeedsMustBeThere() {
        let offer = McpOffer(title: "X", source: "catalog",
                             needs: [McpNeed(name: "KEY", prompt: "Key", secret: true, required: true, default: nil),
                                     McpNeed(name: "REGION", prompt: "Region", secret: false, required: true, default: "eu"),
                                     McpNeed(name: "TEAM", prompt: "Team", secret: false, required: false, default: nil)]) { to, values in
            McpAddRequest(source: "catalog", to: to, values: values)
        }
        XCTAssertTrue(offer.missing([:]))
        XCTAssertTrue(offer.missing(["KEY": "  "]))
        XCTAssertFalse(offer.missing(["KEY": "k"]))
    }

    func testANameHermesTakes() {
        XCTAssertEqual(McpForm.name("  My Tools "), "my-tools")
        XCTAssertNil(McpForm.nameProblem("My Tools"))
        XCTAssertNil(McpForm.nameProblem(""), "nothing typed yet isn't a mistake")
        XCTAssertNotNil(McpForm.nameProblem("tools!"))
        XCTAssertNotNil(McpForm.nameProblem("-tools"))
        XCTAssertNotNil(McpForm.nameProblem(String(repeating: "a", count: 49)))
        XCTAssertNotNil(McpForm.addressProblem("example.com/mcp"))
        XCTAssertNil(McpForm.addressProblem(" https://example.com/mcp"))
    }

    func testPastedSettings() {
        let pasted = McpForm.settings("API_KEY = abc=1\n# a note=x\n\nnonsense\nREGION=eu")
        XCTAssertEqual(pasted.map(\.name), ["API_KEY", "REGION"])
        XCTAssertEqual(pasted.map(\.value), ["abc=1", "eu"])
        XCTAssertEqual(McpForm.env(pasted + [McpForm.Setting(name: "EMPTY", value: "")]), ["API_KEY": "abc=1", "REGION": "eu"])
        XCTAssertNil(McpForm.env([McpForm.Setting()]))
    }

    func testAServerKeepsItsColour() {
        XCTAssertEqual(McpTile.colour("linear"), McpTile.colour("linear"))
    }

    // MARK: - Back from the sign-in page without a connection

    @MainActor
    func testASignInGoesOnWhenTheConnectionReturns() async throws {
        let host = try FakeHost()
        try await host.start()
        defer { host.stop() }
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default"], activeProfileId: "default").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        gateway.minimumRetryInterval = 0
        let callback = URL(string: "lekora://mcp-oauth?code=c1&state=s1")!

        // Not connected at all when the page returns.
        var waited: [Bool] = []
        let first = await McpReturn.finish("f1", callback, name: "linear", for: "default", on: gateway, pause: .milliseconds(20)) { waited.append($0) }
        XCTAssertEqual(first.status, "approved")
        XCTAssertEqual(waited.first, true)
        XCTAssertEqual(waited.last, false)

        // The reply is lost: the same sign-in is handed over again, not started again.
        host.loseReplies = ["mcp.signin.finish"]
        let second = await McpReturn.finish("f1", callback, name: "linear", for: "default", on: gateway, pause: .milliseconds(20))
        XCTAssertEqual(second.status, "approved")
        XCTAssertEqual(host.received(type: "mcp.signin.finish").count, 3)
        XCTAssertEqual(host.received(type: "mcp.signin.start").count, 0)
    }

    /// An older plugin forgets a finished sign-in, so the server list has to say whether it worked. It can't
    /// for an agent that was signed in before.
    @MainActor
    func testAnOlderSignInIsntTakenForThisOne() async throws {
        for (before, status) in [(false, "approved"), (true, "error"), (nil, "error")] as [(Bool?, String)] {
            let host = try FakeHost()
            host.forgetsSignIns = true
            host.mcpServers = [["name": "linear", "description": "", "source": "catalog", "kind": "url", "url": "https://linear.example/mcp",
                                "auth": "oauth", "agents": [["profile_id": "default", "enabled": true, "tools": "all", "signed_in": true]]]]
            try await host.start()
            defer { host.stop() }
            let store = InMemoryCredentialStore()
            try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                          deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                          enabledProfileIds: ["default"], activeProfileId: "default").save(to: store)
            let gateway = GatewayClient(keychain: store, requireTLS: false)
            gateway.minimumRetryInterval = 0
            await gateway.resumeSavedSession()
            let signedIn = await McpReturn.signedIn("linear", "default", gateway)
            XCTAssertEqual(signedIn, true)
            let unknown = await McpReturn.signedIn("gone", "default", gateway)
            XCTAssertNil(unknown)
            host.loseReplies = ["mcp.signin.finish"]
            let result = await McpReturn.finish("f1", URL(string: "lekora://mcp-oauth?code=c1&state=s1")!, name: "linear", for: "default",
                                                on: gateway, before: Task { before }, pause: .milliseconds(20))
            XCTAssertEqual(result.status, status, "signed in before: \(String(describing: before))")
            if status == "error" { XCTAssertTrue(result.error?.contains("can't tell") == true) }
        }
    }

    @MainActor
    func testASignInGivesUpPlainlyWithoutShowingTheCode() async throws {
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: "inst", instanceName: "Gone", deviceId: "dev_1", deviceToken: "t",
                      endpoints: ["ws://127.0.0.1:9"], enabledProfileIds: ["default"], activeProfileId: "default").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        let result = await McpReturn.finish("f1", URL(string: "lekora://mcp-oauth?code=c1&state=s1")!, name: "linear", for: "default",
                                            on: gateway, patience: 0.1, pause: .milliseconds(20))
        XCTAssertEqual(result.status, "error")
        XCTAssertFalse(result.error?.contains("c1") ?? true)
    }
}
