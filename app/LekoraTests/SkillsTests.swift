import XCTest
@testable import Lekora

/// Skills (docs/skills.md).
@MainActor
final class SkillsTests: XCTestCase {
    private var host: FakeHost!

    override func setUp() async throws {
        host = try FakeHost()
        host.profiles = [["profile_id": "default", "name": "Home", "avatar": "sparkles"]]
        host.history = [(1, "assistant", "Hi", "default")]
        try await host.start()
    }

    override func tearDown() async throws {
        host.stop()
        host = nil
    }

    private func connected() async throws -> GatewayClient {
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default"], activeProfileId: "default").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.resumeSavedSession()
        _ = await waitUntil { !gateway.timeline.entries.isEmpty }
        return gateway
    }

    func testListAndTurnOff() async throws {
        let gateway = try await connected()
        let skills = try await gateway.skills(for: "default")
        XCTAssertEqual(skills.map(\.name), ["golf", "hermes-agent"])
        XCTAssertEqual(skills.last?.essential, true)
        let off = try await gateway.setSkill("golf", enabled: false, for: "default")
        XCTAssertFalse(off.enabled)
        let sent = host.received(type: "skill.enable").compactMap { $0["profile_id"] as? String }
        XCTAssertEqual(sent, ["default"])
    }

    func testEverySkillWithItsAgentsThenGiveItToAnother() async throws {
        let gateway = try await connected()
        let all = try await gateway.allSkills()
        XCTAssertEqual(all.map(\.name), ["golf", "hermes-agent"])
        XCTAssertEqual(all.first?.agents.map(\.profile_id), ["default"])
        let copied = try await gateway.copySkill("golf", from: "default", to: ["coder"])
        XCTAssertEqual(copied.added, ["coder"])
        let sent = host.received(type: "skill.copy").first
        XCTAssertEqual(sent?["profile_id"] as? String, "default")
        XCTAssertEqual((sent?["data"] as? [String: Any])?["to"] as? [String], ["coder"])
    }

    func testCatalogScanThenInstall() async throws {
        let gateway = try await connected()
        let found = try await gateway.searchSkills("pdf")
        XCTAssertEqual(found.first?.identifier, "official/pdf")
        let scan = try await gateway.scanSkill("official/pdf")
        XCTAssertEqual(scan.policy, "allow")
        XCTAssertEqual(scan.verdict, "safe")
        let installed = try await gateway.installSkill("official/pdf", for: "default")
        XCTAssertEqual(installed.source, "hub")
    }

    func testDraftComesBackWithAHeader() async throws {
        let gateway = try await connected()
        let draft = try await gateway.draftSkill("A weekly review")
        XCTAssertEqual(draft.name, "weekly-review")
        XCTAssertTrue(draft.content.hasPrefix("---\nname: weekly-review"))
    }

    /// MCP servers (docs/mcp.md): list, add from the registry, then sign in on the phone.
    func testMcpServersAddAndSignIn() async throws {
        let gateway = try await connected()
        let servers = try await gateway.mcpServers()
        XCTAssertEqual(servers.map(\.name), ["deepwiki"])
        XCTAssertEqual(servers.first?.agents.first?.tools, "all")
        let found = try await gateway.searchMcpRegistry("weather")
        XCTAssertEqual(found.first?.runnable, true)
        let added = try await gateway.addMcpServer(McpAddRequest(source: "registry", name: "weather", id: "io.github.acme/weather",
                                                                 to: ["default"]))
        XCTAssertEqual(added.added, ["default"])
        XCTAssertEqual(added.test?.sign_in, true, "it asks for an account sign-in")
        let sent = host.received(type: "mcp.add").first
        XCTAssertEqual((sent?["data"] as? [String: Any])?["source"] as? String, "registry")
        XCTAssertNil((sent?["data"] as? [String: Any])?["bearer"], "nothing that isn't set is sent")
        let started = try await gateway.startMcpSignIn("weather", for: "default", redirect: McpSignInButton.appReturn)
        XCTAssertEqual(started.status, "authorization_required")
        let done = try await gateway.finishMcpSignIn(started.flow_id ?? "", callback: URL(string: "lekora://mcp-oauth?code=c&state=s1")!)
        XCTAssertEqual(done.status, "approved")
        let listed = try await gateway.mcpServers()
        XCTAssertEqual(listed.last?.agents.first?.signed_in, false, "the list comes from Hermes")
        XCTAssertEqual(LKMcpText.source("registry"), "Public Registry (not vetted)")
    }

    func testLekorasOwnSkillIsLabelled() {
        XCTAssertEqual(LKSkillText.source("lekora"), "From Lekora")
    }

    func testWords() {
        XCTAssertEqual(LKSkillText.source("local"), "Made Here")
        XCTAssertEqual(LKSkillText.source("hub"), "From the Catalog")
        XCTAssertEqual(LKSkillText.trust("builtin"), "Official")
        XCTAssertEqual(LKSkillText.trust("community"), "Community")
        XCTAssertEqual(LKSkillText.verdict("dangerous"), "Dangerous")
    }

    // MARK: - The list

    private func skill(_ name: String, _ words: String = "", category: String? = nil, _ agents: [(String, String, Bool)]) -> SharedSkill {
        SharedSkill(name: name, description: words, category: category, agents: agents.map {
            .init(profile_id: $0.0, source: $0.1, enabled: $0.2, essential: false, trust: nil)
        })
    }

    private var several: [SharedSkill] {
        [skill("apple-notes", "Search notes", category: "apple", [("home", "builtin", true), ("ted", "local", false)]),
         skill("arxiv", "Find papers", category: "research", [("home", "builtin", false)]),
         skill("golf", "My golf notes", [("ted", "local", true)]),
         skill("pdf", "Read PDFs", category: "documents", [("home", "hub", true)]),
         skill("lekora-tools", "Artifacts and files", [("home", "lekora", true)]),
         skill("loose", "No category", [("home", "builtin", true)])]
    }

    func testWhatYouMadeOrAddedComesFirstThenBuiltInByCategory() {
        let groups = SkillList.groups(several)
        XCTAssertEqual(groups.map(\.kind), [.made, .catalog, .lekora, .builtIn, .builtIn, .builtIn])
        XCTAssertEqual(groups.map(\.category), [nil, nil, nil, "Apple", "Research", "Other"])
        XCTAssertEqual(groups[3].skills.first?.kind, .builtIn, "a copy given to another agent is still Hermes' own")
    }

    func testChipsCountOnlyWhatIsThere() {
        XCTAssertEqual(SkillList.chips(several).map(\.filter), [.all, .kind(.made), .kind(.catalog), .kind(.builtIn), .off])
        XCTAssertEqual(SkillList.chips(several).map(\.count), [6, 1, 1, 3, 2])
        XCTAssertEqual(SkillList.chips(several, agent: "ted").map(\.count), [2, 1, 1, 1])
        XCTAssertEqual(SkillList.chips([several[2]]), [], "nothing to narrow down")
        XCTAssertEqual(SkillList.chips([several[2]], chosen: .off).last?.count, 0, "the chosen one stays, so you can leave it")
        XCTAssertEqual(SkillList.counts(several), ["home": 5, "ted": 2])
    }

    func testOffIsSaidForWhomItIsOff() {
        let name: (String) -> String = { $0.capitalized }
        XCTAssertEqual(SkillList.offWords(several[0], name: name), "Off for Ted")
        XCTAssertEqual(SkillList.offWords(several[0], agent: "ted", name: name), "Off")
        XCTAssertNil(SkillList.offWords(several[0], agent: "home", name: name))
        XCTAssertEqual(SkillList.offWords(several[1], name: name), "Off")
        XCTAssertNil(SkillList.offWords(several[2], name: name))
    }

    func testSearchFindsEveryWordAnywhereNamesFirst() {
        let name: (String) -> String = { $0.capitalized }
        XCTAssertEqual(SkillList.search(several, "notes", agentName: name).map(\.name), ["apple-notes", "golf"])
        XCTAssertEqual(SkillList.search(several, "ted golf", agentName: name).map(\.name), ["golf"])
        XCTAssertEqual(SkillList.search(several, "nothing", agentName: name), [])
    }

    func testLongGroupsFold() {
        XCTAssertEqual(SkillList.shown(12, limit: 4, open: false), 4)
        XCTAssertEqual(SkillList.shown(5, limit: 4, open: false), 5, "one more isn't worth a tap")
        XCTAssertEqual(SkillList.shown(12, limit: 4, open: true), 12)
    }

    // MARK: - Words

    func testReadableNames() {
        XCTAssertEqual(LKSkillText.title("apple-notes"), "Apple Notes")
        XCTAssertEqual(LKSkillText.title("github_pr-review"), "GitHub Pr Review")
        XCTAssertEqual(LKSkillText.title("ocr-and-documents"), "OCR and Documents")
        XCTAssertEqual(LKSkillText.slug("  Weekly Review! (Café)"), "weekly-review-cafe")
        XCTAssertEqual(LKSkillText.slug("???"), "")
        XCTAssertEqual(LKSkillText.description(">"), "", "a description on the next lines")
    }

    func testRemovingSaysWhatHappens() {
        XCTAssertEqual(LKSkillText.removing([("Ted", "hub")]), "Hermes uninstalls it from Ted.")
        XCTAssertTrue(LKSkillText.removing([("Ted", "local")]).contains("isn't lost"))
        XCTAssertTrue(LKSkillText.removing([("Ted", "builtin")]).contains("won't add it back"))
        let both = LKSkillText.removing([("Ted", "hub"), ("Home", "local")])
        XCTAssertTrue(both.hasPrefix("Hermes uninstalls it from Ted. For Home it's moved to a backup"))
        XCTAssertEqual(LKSkillText.who(["Home", "Ted"], of: 2), "everyone")
        XCTAssertEqual(LKSkillText.who(["Home", "Ted"], of: 3), "Home and Ted")
        XCTAssertEqual(LKSkillText.who(["Home"], of: 1), "Home")
    }

    func testTheSafetyCheckInPlainWords() {
        func scan(_ verdict: String, _ policy: String, _ severities: [String] = []) -> SkillScan {
            SkillScan(name: "x", source: nil, trust_level: nil, verdict: verdict, summary: nil, policy: policy, policy_reason: nil,
                      findings: severities.map { .init(severity: $0, category: "network", file: nil, line: nil, description: $0) })
        }
        XCTAssertEqual(LKSkillText.verdictTitle(scan("safe", "allow")), "Looks Safe")
        XCTAssertEqual(LKSkillText.verdictTitle(scan("caution", "block")), "Hermes Won't Install It")
        XCTAssertTrue(LKSkillText.verdictWords(scan("caution", "ask", ["low"])).hasPrefix("Hermes found 1 thing worth a look"))
        XCTAssertEqual(LKSkillText.bySeverity(scan("caution", "ask", ["low", "critical", "medium", "high"]).findings).map(\.severity),
                       ["critical", "high", "medium", "low"])
        XCTAssertNil(LKSkillText.finding("something new"))
        let found = [("a", "community"), ("b", "builtin"), ("c", "trusted"), ("d", "community")].map {
            CatalogSkill(name: $0.0, identifier: $0.0, source: "", trust_level: $0.1, description: "")
        }
        XCTAssertEqual(LKSkillText.byTrust(found).map(\.name), ["b", "c", "a", "d"])
    }

    // MARK: - The file

    private let file = "---\nname: golf\ndescription: >\n  Notes about\n  my golf\nmetadata:\n  tags: [sport]\n---\n\n## Steps\n\nPlay.\n"

    func testAFileKeepsWhatYouDidNotChange() throws {
        let document = try XCTUnwrap(SkillDocument(file))
        XCTAssertEqual(document.value("description"), "Notes about my golf")
        XCTAssertTrue(document.isBlock("description"))
        XCTAssertEqual(SkillEditorView.content(from: document, original: file, name: "golf", words: "Notes about my golf", text: "## Steps\n\nPlay."),
                       file, "nothing changed")
        XCTAssertEqual(SkillEditorView.content(from: document, original: file, name: "golf", words: "Say \"fore\"", text: "## Steps\n\nWin."),
                       "---\nname: golf\ndescription: 'Say \"fore\"'\nmetadata:\n  tags: [sport]\n---\n\n## Steps\n\nWin.\n")
        XCTAssertNil(SkillDocument("No header"))
        XCTAssertEqual(SkillEditorView.content(from: nil, original: "No header", name: "x", words: "", text: "Still none"), "Still none")
    }

    func testANewFileHasAHeader() throws {
        let made = SkillEditorView.content(from: nil, original: nil, name: "weekly-review", words: "Sum up: my week", text: "Do it.")
        XCTAssertEqual(made, "---\nname: weekly-review\ndescription: \"Sum up: my week\"\nversion: 1.0.0\n---\n\nDo it.\n")
        XCTAssertEqual(SkillDocument(made)?.value("description"), "Sum up: my week")
    }

    // MARK: - Reading it

    func testInstructionsBecomeReadableBlocks() {
        let blocks = SkillBlock.parse("# Golf\n\nPlay it\nwell.\n\n- One\n  more\n  - Two\n1. Three\n- [ ] Four\n\n> Quiet\n\n```sh\nls\n```\n| a | b |\n|---|---|\n| 1 | 2 |\n---\n")
        XCTAssertEqual(blocks, [.heading(1, "Golf"), .paragraph("Play it well."),
                                .item(depth: 0, marker: "•", text: "One more"), .item(depth: 1, marker: "•", text: "Two"),
                                .item(depth: 0, marker: "1.", text: "Three"), .item(depth: 0, marker: "☐", text: "Four"),
                                .quote("Quiet"), .code("ls"), .table([["a", "b"], ["1", "2"]]), .rule])
    }

    func testLongInstructionsFoldNotRightAfterAHeading() {
        let long = String(repeating: "word ", count: 100)
        let blocks: [SkillBlock] = [.paragraph(long), .heading(2, "Next"), .paragraph(long), .paragraph(long), .paragraph(long)]
        XCTAssertEqual(SkillBlock.folded(blocks), 1)
        XCTAssertEqual(SkillBlock.folded([.paragraph(long)]), 1)
        XCTAssertEqual(SkillBlock.folded([.paragraph(long), .paragraph(String(repeating: "a", count: 300)), .paragraph(String(repeating: "b", count: 100))]), 3)
    }

    // MARK: - Newer versions, and lost replies

    private static func skill(_ words: String) -> String { "---\nname: golf\ndescription: Golf\n---\n\n\(words)\n" }

    func testAnEditOfAnOlderVersionAsksFirst() async throws {
        let gateway = try await connected()
        let opened = Self.skill("Opened"), mine = Self.skill("Mine"), theirs = Self.skill("Theirs")
        host.skillFiles = ["default/golf": theirs, "coder/golf": opened]
        let saver = SkillSaver()
        let newer = try await saver.newer(than: opened, saving: mine, name: "golf", for: ["default", "coder"], on: gateway)
        XCTAssertEqual(newer.map(\.id), ["default"])
        XCTAssertEqual(newer.first?.content, theirs)
        do {
            try await saver.save(mine, over: opened, name: "golf", for: "default", on: gateway)
            XCTFail("the plugin refuses it too")
        } catch let error as HostError { XCTAssertEqual(error.code, "SKILL_CHANGED") }
        XCTAssertEqual(host.skillFiles["default/golf"], theirs)
        saver.replace(newer)  // you saw it and kept yours
        let left = try await saver.newer(than: opened, saving: mine, name: "golf", for: ["default", "coder"], on: gateway)
        XCTAssertTrue(left.isEmpty)
        for id in ["default", "coder"] { try await saver.save(mine, over: opened, name: "golf", for: id, on: gateway) }
        XCTAssertEqual(Set(host.skillFiles.values), [mine])
    }

    func testYourOwnSaveIsntSomeoneElsesVersion() async throws {
        let gateway = try await connected()
        let opened = Self.skill("Opened"), mine = Self.skill("Mine"), again = Self.skill("Mine, again")
        host.skillFiles = ["default/golf": opened, "coder/golf": opened]
        let saver = SkillSaver()
        // Saved for one agent; for the other it arrived, but its reply was lost.
        try await saver.save(mine, over: opened, name: "golf", for: "default", on: gateway)
        host.loseReplies = ["skill.save"]
        do {
            try await saver.save(mine, over: opened, name: "golf", for: "coder", on: gateway)
            XCTFail("the reply was lost")
        } catch { XCTAssertTrue(OneAdd.replyLost(error)) }
        let back = await gateway.comesBack()
        XCTAssertTrue(back)
        let newer = try await saver.newer(than: opened, saving: again, name: "golf", for: ["default", "coder"], on: gateway)
        XCTAssertTrue(newer.isEmpty, "both are your own words")
        for id in ["default", "coder"] { try await saver.save(again, over: opened, name: "golf", for: id, on: gateway) }
        XCTAssertEqual(Set(host.skillFiles.values), [again])
        host.skillFiles["coder/golf"] = Self.skill("Theirs")
        let theirs = try await saver.newer(than: opened, saving: mine, name: "golf", for: ["default", "coder"], on: gateway)
        XCTAssertEqual(theirs.map(\.id), ["coder"])
    }

    func testTheSameNewerVersionIsAskedAboutOnce() {
        let clashes = SkillEditorView.clashes([("a", "1"), ("b", "2"), ("c", "1")], mine: "0") { $0.uppercased() }
        XCTAssertEqual(clashes.map(\.title), ["For A and C", "For B"])
        XCTAssertEqual(clashes.map(\.newer), ["1", "2"])
    }

    func testANewSkillWhoseReplyWasLostIsNotRefusedNextTime() async throws {
        let gateway = try await connected()
        let saver = SkillSaver()
        host.loseReplies = ["skill.save"]
        do {
            try await saver.create(Self.skill("Mine"), name: "golf", category: nil, for: "default", on: gateway)
            XCTFail("the reply was lost")
        } catch { XCTAssertTrue(OneAdd.replyLost(error)) }
        let back = await gateway.comesBack()
        XCTAssertTrue(back)
        try await saver.create(Self.skill("Mine"), name: "golf", category: nil, for: "default", on: gateway)
        do {
            try await saver.create(Self.skill("Other"), name: "golf", category: nil, for: "default", on: gateway)
            XCTFail("a different one with that name")
        } catch let error as HostError { XCTAssertEqual(error.code, "SKILL_EXISTS") }
    }
}
