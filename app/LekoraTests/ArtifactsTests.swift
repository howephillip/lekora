import XCTest
@testable import Lekora

/// Artifacts (docs/artifacts.md).
final class ArtifactsTests: XCTestCase {
    func testDocumentsAreLaidOut() {
        let html = Markdown.html("""
        # Plan
        Some **bold**, *soft* and `code` with a [link](https://example.com).

        - one
        - two
          - nested
        1. first

        > quoted

        | A | B |
        |---|---|
        | 1 | 2 |

        ```
        let x = 1 < 2
        ```
        ---
        """)
        XCTAssertTrue(html.contains("<h1>Plan</h1>"))
        XCTAssertTrue(html.contains("<strong>bold</strong>") && html.contains("<em>soft</em>") && html.contains("<code>code</code>"))
        XCTAssertTrue(html.contains("<a href=\"https://example.com\">link</a>"))
        XCTAssertTrue(html.contains("<ul><li>one</li><li>two<ul><li>nested</li></ul></li></ul>"))
        XCTAssertTrue(html.contains("<ol><li>first</li></ol>"))
        XCTAssertTrue(html.contains("<blockquote><p>quoted</p></blockquote>"))
        XCTAssertTrue(html.contains("<th>A</th>") && html.contains("<td>2</td>"))
        XCTAssertTrue(html.contains("let x = 1 &lt; 2"), "code is shown, not run")
        XCTAssertTrue(html.contains("<hr>"))
    }

    func testADocumentCantCarryItsOwnScript() {
        let html = Markdown.html("Hi <script>alert(1)</script> [x](javascript:alert(1))")
        XCTAssertFalse(html.contains("<script>"))
        XCTAssertTrue(html.contains("href=\"#\""))
    }

    func testEachKindBecomesAPage() {
        XCTAssertTrue(ArtifactRendering.html(kind: "html", content: "<html><head></head><body>x</body></html>")
            .contains("name=\"viewport\""), "phone-sized")
        XCTAssertTrue(ArtifactRendering.html(kind: "code", content: "a\nb", language: "python").contains("<td class=\"n\">2</td>"))
        XCTAssertTrue(ArtifactRendering.html(kind: "text", content: "<b>").contains("&lt;b&gt;"))
        XCTAssertTrue(ArtifactRendering.html(kind: "svg", content: "<svg></svg>").contains("<svg></svg>"))
    }

    func testSharedFileNames() {
        XCTAssertEqual(ArtifactRendering.fileName(title: "Ramen / night", kind: "html", language: nil), "Ramen - night.html")
        XCTAssertEqual(ArtifactRendering.fileName(title: "Plan", kind: "markdown", language: nil), "Plan.md")
        XCTAssertEqual(ArtifactRendering.fileName(title: "Script", kind: "code", language: "Python"), "Script.py")
        XCTAssertEqual(ArtifactRendering.fileName(title: "", kind: "svg", language: nil), "Artifact.svg")
    }

    func testCardsAndRequestsDecode() throws {
        let json = #"{"seq":4,"role":"assistant","text":"","artifact":{"artifact_id":"art_1","title":"Plan","kind":"markdown","version":2,"action":"updated"}}"#
        let message = try JSONDecoder().decode(ChatMessageData.self, from: Data(json.utf8))
        XCTAssertEqual(message.artifact?.title, "Plan")
        XCTAssertEqual(message.artifact?.action, "updated")
        var timeline = ChatTimeline()
        timeline.applyIncoming(seq: 4, profileId: "a", role: "assistant", text: "", artifact: message.artifact)
        XCTAssertEqual(timeline.entries.first?.artifact?.version, 2)

        let envelope = GatewayClient.makeChatSendEnvelope(text: "Make it blue", instanceId: "i", profileId: "a", about: "art_1")
        let sent = try JSONSerialization.jsonObject(with: JSONEncoder().encode(envelope)) as? [String: Any]
        XCTAssertEqual(((sent?["data"] as? [String: Any])?["about"] as? [String: Any])?["artifact_id"] as? String, "art_1")
    }

    @MainActor
    func testListOpenSaveAndFollowChanges() async throws {
        let host = try FakeHost()
        host.profiles = [["profile_id": "default", "name": "Default", "avatar": "sparkles"]]
        host.artifacts = [["artifact_id": "art_1", "title": "Plan", "kind": "markdown", "versions": ["# Plan"]]]
        try await host.start()
        defer { host.stop() }
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default"], activeProfileId: "default").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.resumeSavedSession()

        let listed = try await gateway.artifacts(for: "default")
        XCTAssertEqual(listed.map(\.title), ["Plan"])
        let opened = try await gateway.artifact("art_1", in: "default")
        XCTAssertEqual(opened.content, "# Plan")
        let saved = try await gateway.saveArtifact("art_1", content: "# Plan\n- mine", baseVersion: 1, in: "default")
        XCTAssertEqual(saved.version, 2)
        do {
            _ = try await gateway.saveArtifact("art_1", content: "# stale", baseVersion: 1, in: "default")
            XCTFail("an edit from an older version is refused")
        } catch let error as HostError {
            XCTAssertEqual(error.code, "ARTIFACT_CHANGED")
        }
        let first = try await gateway.artifact("art_1", version: 1, in: "default")
        XCTAssertEqual(first.content, "# Plan", "earlier versions stay")

        // What the page remembers is kept on the Hermes instance and comes back at the next opening.
        XCTAssertNil(opened.page_state)
        try await gateway.saveArtifactPageState("art_1", state: ["count": "5"], in: "default")
        let reopened = try await gateway.artifact("art_1", in: "default")
        XCTAssertEqual(reopened.page_state, ["count": "5"])

        host.announceArtifactChange("art_1", version: 3, profile: "default")
        let followed = await waitUntil { gateway.artifactVersions["art_1"] == 3 }
        XCTAssertTrue(followed, "an open viewer learns there's a newer version")
    }
}


/// A card's page remembers its changes between openings (owner, 2026-11-22).
@MainActor
final class ArtifactPageMemoryTests: XCTestCase {
    func testThePageGetsBackWhatItKeptAndReportsChanges() async throws {
        let controller = ArtifactWebController(reportsErrors: true)
        var reported: [String: String]?
        controller.onPageState = { reported = $0 }
        let page = """
        <!doctype html><body><script>
        var n = Number(localStorage.getItem('count') || '0');
        localStorage.setItem('count', String(n + 1));
        document.title = 'count ' + (n + 1);
        </script></body>
        """
        controller.show(page, artifactId: "art_mem", remembering: ["count": "5", "theme": "dark"])
        let saved = await waitUntil(timeout: 60) { reported != nil }  // a cold simulator can take ~25 s to start WebKit
        XCTAssertTrue(saved, "a change is reported")
        XCTAssertEqual(reported, ["count": "6", "theme": "dark"], "it started from what was kept, and everything is kept")

        reported = nil
        controller.show(page, artifactId: "art_mem", remembering: nil)
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertNil(reported, "comparisons and other pages keep nothing")
    }

    /// What listens holds the viewer, which holds the page: kept, a closed artifact stayed in memory, running.
    func testClosingSavesTheLastChangeThenLetsGo() async throws {
        let controller = ArtifactWebController(reportsErrors: true)
        var reported: [String: String]?
        controller.onPageState = { reported = $0 }
        controller.show("<!doctype html><body><script>localStorage.setItem('count', '1');</script></body>",
                        artifactId: "art_close", remembering: [:])
        let loaded = await waitUntil(timeout: 60) { !controller.loading }
        XCTAssertTrue(loaded)
        await controller.close()
        XCTAssertEqual(reported, ["count": "1"], "saved first")
        XCTAssertNil(controller.onPageState)
    }
}

/// The viewer stays on the artifact's own page (docs/artifacts.md, "Viewer").
final class ArtifactNavigationTests: XCTestCase {
    private func go(_ url: String, tapped: Bool = false, mainFrame: Bool? = true) -> ArtifactNavigation {
        ArtifactNavigation.decide(URL(string: url), tapped: tapped, mainFrame: mainFrame, home: "art_1.artifact.lekora.invalid")
    }

    func testItsOwnPageAndWhatsEmbeddedLoad() {
        XCTAssertEqual(go("https://art_1.artifact.lekora.invalid/"), .stay)
        XCTAssertEqual(go("https://art_1.artifact.lekora.invalid/#details", tapped: true), .stay, "a place on the page, not Safari")
        XCTAssertEqual(go("about:blank"), .stay)
        XCTAssertEqual(go("https://maps.example.com/", mainFrame: false), .stay, "embedded")
        XCTAssertEqual(go("about:srcdoc", mainFrame: false), .stay)
    }

    func testTappedLinksOpenOutside() {
        for link in ["https://example.com", "http://example.com", "mailto:a@example.com", "tel:123"] {
            XCTAssertEqual(go(link, tapped: true), .openOutside, link)
            XCTAssertEqual(go(link, tapped: true, mainFrame: nil), .openOutside, link)
        }
    }

    func testNothingElseTakesItsPlace() {
        XCTAssertEqual(go("https://example.com/sign-in"), .refuse, "a script, a form or a redirect")
        XCTAssertEqual(go("https://art_2.artifact.lekora.invalid/"), .refuse, "another artifact's address")
        XCTAssertEqual(go("http://art_1.artifact.lekora.invalid/"), .refuse, "not encrypted, so anyone could answer")
        XCTAssertEqual(go("https://example.com", mainFrame: nil), .refuse, "a window it opens itself")
        XCTAssertEqual(go("https://art_1.artifact.lekora.invalid/x", tapped: true, mainFrame: nil), .refuse)
        XCTAssertEqual(go("lekora-pair://pair?token=x", tapped: true), .refuse)
        XCTAssertEqual(go("blob:https://art_1.artifact.lekora.invalid/1", tapped: true), .refuse)
    }
}

/// Comments on lines, sent together (docs/artifacts.md, "Comments").
final class ArtifactCommentsTests: XCTestCase {
    func testLinesPagesCanBeCommentedOnAndWebPagesStaySealed() {
        let code = ArtifactRendering.html(kind: "code", content: "a\nb", language: "swift")
        XCTAssertTrue(code.contains("data-line=\"2\"") && code.contains("lekoraLines"))
        let page = ArtifactRendering.html(kind: "html", content: "<p>hi</p>")
        XCTAssertFalse(page.contains("lekoraLines"), "a web page never gets the bridge to the app")
        let source = ArtifactRendering.html(kind: "html", content: "<p>hi</p>", source: true)
        XCTAssertTrue(source.contains("data-line=\"1\"") && source.contains("&lt;p&gt;"), "its source, escaped, as lines")
        XCTAssertTrue(ArtifactRendering.commentable(kind: "text", source: false))
        XCTAssertFalse(ArtifactRendering.commentable(kind: "markdown", source: false))
        XCTAssertTrue(ArtifactRendering.commentable(kind: "markdown", source: true))
    }

    func testQuotesAreTheLinesCommentedOn() {
        let text = "one\ntwo\nthree\nfour"
        XCTAssertEqual(ArtifactRendering.lines(text, from: 2, to: 3), "two\nthree")
        XCTAssertEqual(ArtifactRendering.lines(text, from: 4, to: 9), "four")
        XCTAssertEqual(ArtifactRendering.lines(text, from: 7, to: 8), "")
    }

    func testAReviewTravelsAndComesBack() throws {
        let comments = [ReviewComment(lineStart: 3, lineEnd: 5, quote: "x\ny\nz", comment: "Tidy this")]
        let envelope = GatewayClient.makeChatSendEnvelope(text: "", instanceId: "i", profileId: "a", about: "art_1", review: comments)
        let sent = try JSONSerialization.jsonObject(with: JSONEncoder().encode(envelope)) as? [String: Any]
        let review = (sent?["data"] as? [String: Any])?["review"] as? [[String: Any]]
        XCTAssertEqual(review?.first?["line_start"] as? Int, 3)
        XCTAssertNil(review?.first?["id"], "the draft's id stays on the phone")
        let json = #"{"seq":9,"role":"user","text":"","about":{"artifact_id":"art_1","title":"Plan","kind":"code","version":2},"review":[{"line_start":3,"line_end":5,"quote":"x","comment":"Tidy this"}]}"#
        let message = try JSONDecoder().decode(ChatMessageData.self, from: Data(json.utf8))
        XCTAssertEqual(message.review?.first?.lines, "Lines 3–5")
        let drafts = ReviewDraft(comments).reviewComments
        XCTAssertEqual(drafts.first?.id, comments.first?.id, "drafts keep their ids on the phone")
    }
}

/// Previews, diagrams, components and what changed (docs/artifacts.md).
final class ArtifactsPlusTests: XCTestCase {
    func testWhatChangedBetweenVersions() {
        let diff = ArtifactRendering.changes(from: "a\nb\nc", to: "a\nB\nc\nd")
        XCTAssertEqual(diff, " a\n-b\n+B\n c\n+d")
        XCTAssertTrue(ArtifactRendering.changesPage(from: "a", to: "b").contains("<span class=\"removed\">-a</span>"))
    }

    func testDiagramsAndComponentsAreDrawnByTheirLibraries() {
        let diagram = ArtifactRendering.html(kind: "mermaid", content: "flowchart TD\n A-->B")
        XCTAssertTrue(diagram.contains("mermaid.esm.min.mjs") && diagram.contains("A--&gt;B"), "escaped source, drawn by Mermaid")
        let app = ArtifactRendering.html(kind: "react", content: "export default function App() { return <b>hi</b> } // </script>")
        XCTAssertTrue(app.contains("@babel/standalone") && app.contains("react-dom"))
        XCTAssertFalse(app.contains("// </script>"), "the component's text can't end the page's script early")
        XCTAssertEqual(ArtifactRendering.kindName("react"), "Interactive")
        XCTAssertEqual(ArtifactRendering.fileName(title: "Flow", kind: "mermaid", language: nil), "Flow.mmd")
    }

    func testCardsCarryTheirFirstLines() throws {
        let json = #"{"artifact_id":"art_1","title":"Script","kind":"code","language":"python","version":1,"excerpt":"import os\nprint(1)"}"#
        let card = try JSONDecoder().decode(ArtifactCard.self, from: Data(json.utf8))
        XCTAssertEqual(card.excerpt, "import os\nprint(1)")
        let coloured = ArtifactExcerpt.coloured("import os", language: "python")
        XCTAssertEqual(String(coloured.characters), "import os")
    }
}

/// The artifacts list: found by words and kind, grouped by day (docs/artifacts.md, "Artifacts list").
final class ArtifactListTests: XCTestCase {
    private func card(_ title: String, _ kind: String, language: String? = nil, version: Int = 1, updated: String? = nil) -> ArtifactCard {
        ArtifactCard(artifact_id: title, title: title, kind: kind, language: language, version: version, updated_at: updated)
    }

    func testFoundByTitleKindAndLanguage() {
        let all = [card("Ramen night", "html"), card("Backup script", "code", language: "python"), card("Trip plan", "markdown")]
        func found(_ words: String, kind: String? = nil) -> [String] { ArtifactList.matching(all, words: words, kind: kind).map(\.title) }
        XCTAssertEqual(found("  ").count, 3)
        XCTAssertEqual(found("ramén"), ["Ramen night"], "accents and capitals don't matter")
        XCTAssertEqual(found("web pages"), ["Ramen night"])
        XCTAssertEqual(found("python"), ["Backup script"])
        XCTAssertEqual(found("code"), ["Backup script"])
        XCTAssertEqual(found("plan document"), ["Trip plan"], "every word, in the title or the kind")
        XCTAssertEqual(found("plan", kind: "html"), [])
        XCTAssertEqual(found("", kind: "markdown"), ["Trip plan"])
    }

    func testKindsToChooseFromOnlyWhenThereAreSeveral() {
        XCTAssertEqual(ArtifactList.kinds([card("a", "html"), card("b", "html")]), [])
        let kinds = ArtifactList.kinds([card("a", "text"), card("b", "html"), card("c", "hologram"), card("d", "html")])
        XCTAssertEqual(kinds.map(\.title), ["Web Pages", "Text"])
        XCTAssertEqual(kinds.map(\.count), [2, 2], "a kind the app doesn't know counts as text")
    }

    func testWhenItChangedAndWhoMadeAVersion() throws {
        let now = try XCTUnwrap(ArtifactWords.date("2026-12-24T18:00:00Z"))
        XCTAssertNotNil(ArtifactWords.date("2026-12-24T18:00:00.123Z"))
        XCTAssertNil(ArtifactWords.date(nil))
        XCTAssertEqual(ArtifactList.when(card("a", "html"), now: now), "")
        XCTAssertTrue(ArtifactList.when(card("a", "html", version: 3, updated: "2026-12-10T18:00:00Z"), now: now).hasSuffix(" · v3"))
        XCTAssertFalse(ArtifactList.when(card("a", "html", updated: "2026-12-10T18:00:00Z"), now: now).contains("v1"))
        let mine = ArtifactVersionInfo(version: 2, author: "user", note: nil, created_at: nil, size: nil)
        let theirs = ArtifactVersionInfo(version: 1, author: "agent", note: nil, created_at: nil, size: nil)
        XCTAssertEqual(ArtifactWords.madeBy(mine, agentName: "Juniper"), "By you")
        XCTAssertEqual(ArtifactWords.madeBy(theirs, agentName: "Juniper"), "By Juniper")
        XCTAssertEqual(ArtifactWords.lines(3, 3), "Line 3")
        XCTAssertEqual(ArtifactWords.lines(3, 5), "Lines 3–5")
        XCTAssertEqual(ArtifactWords.comments(1), "1 comment")
    }

    func testTheListsPictureOfTextIsItsFirstLines() {
        let long = (1...40).map { "line \($0)" }.joined(separator: "\r\n")
        let start = ArtifactPreviews.firstLines(long).split(separator: "\n")
        XCTAssertEqual(start.count, 12)
        XCTAssertEqual(start.first, "line 1")
        XCTAssertEqual(ArtifactPreviews.firstLines(String(repeating: "x", count: 5000)).count, 120)
        XCTAssertEqual(ArtifactPreviews.firstLines("a\n\nb"), "a\n\nb", "empty lines stay")
    }

    /// The list only sends titles and kinds: the first lines of code and text are read once per version, then kept.
    @MainActor
    func testFirstLinesAreReadOnceAndKept() async throws {
        let host = try FakeHost()
        host.profiles = [["profile_id": "default", "name": "Default", "avatar": "sparkles"]]
        let id = "art_\(UUID().uuidString)"
        host.artifacts = [["artifact_id": id, "title": "Plan", "kind": "markdown", "versions": ["# Plan\n- one"]]]
        try await host.start()
        defer { host.stop() }
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default"], activeProfileId: "default").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.resumeSavedSession()
        let listed = try await gateway.artifacts(for: "default")
        let card = try XCTUnwrap(listed.first)
        XCTAssertNil(card.excerpt)
        let first = await ArtifactPreviews.shared.excerpt(for: card, gateway: gateway, profileId: "default")
        XCTAssertEqual(first, "# Plan\n- one")
        host.artifacts = []
        let again = await ArtifactPreviews.shared.excerpt(for: card, gateway: gateway, profileId: "default")
        XCTAssertEqual(again, first, "not asked for again")
    }
}

/// Nothing typed is lost, nobody's version is overwritten unnoticed, and only finished pictures are kept (docs/artifacts.md).
@MainActor
final class ArtifactKeepingTests: XCTestCase {
    private var host: FakeHost!
    private var gateway: GatewayClient!
    private var folder: URL!

    override func setUp() async throws {
        host = try FakeHost()
        host.profiles = [["profile_id": "default", "name": "Default", "avatar": "sparkles"]]
        host.artifacts = [["artifact_id": "art_1", "title": "Plan", "kind": "markdown", "versions": ["# Plan"]],
                          ["artifact_id": "art_page", "title": "Page", "kind": "html", "versions": ["<h1>Hi</h1>"]],
                          ["artifact_id": "art_flow", "title": "Flow", "kind": "mermaid", "versions": ["flowchart LR\n A --> B"]]]
        try await host.start()
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default"], activeProfileId: "default").save(to: store)
        gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.resumeSavedSession()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        host.stop()
        try? FileManager.default.removeItem(at: folder)
    }

    private func versions() -> [String] { host.artifacts[0]["versions"] as? [String] ?? [] }

    func testSavingNeverOverwritesANewerVersionUnnoticed() async throws {
        let gateway = gateway!
        let saving = ArtifactSaving(base: 1) { text, base in
            try await gateway.saveArtifact("art_1", content: text, baseVersion: base, in: "default").version
        } newest: { try await gateway.artifact("art_1", in: "default").version }

        host.artifacts[0]["versions"] = ["# Plan", "# The agent's"]
        let first = try await saving.save("# Mine")
        XCTAssertNil(first)
        XCTAssertTrue(saving.conflict)
        XCTAssertEqual(saving.newer, 2)
        let second = try await saving.save("# Mine")
        XCTAssertNil(second, "a second tap on Save doesn't overwrite it either")
        XCTAssertEqual(versions(), ["# Plan", "# The agent's"])

        // Yet another one before the choice: that one wasn't mentioned, so it's asked again.
        host.artifacts[0]["versions"] = ["# Plan", "# The agent's", "# Another"]
        let third = try await saving.saveAsNewest("# Mine")
        XCTAssertNil(third)
        XCTAssertEqual(saving.newer, 3)
        let saved = try await saving.saveAsNewest("# Mine")
        XCTAssertEqual(saved, 4)
        XCTAssertEqual(versions(), ["# Plan", "# The agent's", "# Another", "# Mine"], "the others stay")
    }

    func testAnOrdinarySaveJustSaves() async throws {
        let gateway = gateway!
        let saving = ArtifactSaving(base: 1) { text, base in
            try await gateway.saveArtifact("art_1", content: text, baseVersion: base, in: "default").version
        } newest: { XCTFail("nothing to look up"); return 0 }
        let saved = try await saving.save("# Mine")
        XCTAssertEqual(saved, 2)
        XCTAssertFalse(saving.conflict)
    }

    func testOnlyAFinishedPictureIsKept() async throws {
        let old = folder.appendingPathComponent("p2-x-art_flow-v1.png")
        try Data("old".utf8).write(to: old)
        func pictures() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path) }

        let hasty = ArtifactPreviews(folder: folder, looks: 0)  // gives up before the drawing is ready
        XCTAssertEqual(try pictures(), [], "pictures from before can't be trusted")
        let flow = ArtifactCard(artifact_id: "art_flow", title: "Flow", kind: "mermaid", version: 1)
        let unfinished = await hasty.image(for: flow, gateway: gateway, profileId: "default")
        XCTAssertNil(unfinished)
        XCTAssertEqual(try pictures(), [], "an unfinished drawing isn't kept")

        let page = ArtifactCard(artifact_id: "art_page", title: "Page", kind: "html", version: 1)
        let patient = ArtifactPreviews(folder: folder)
        let drawn = await patient.image(for: page, gateway: gateway, profileId: "default")
        XCTAssertNotNil(drawn)
        XCTAssertEqual(try pictures().count, 1)
    }

    func testForgettingAnInstanceDeletesItsPicturesAndFirstLinesOnly() async throws {
        let mine = ["p3-inst_a-art_1-v1.png", "p3-inst_a-art_1-v12.png", "e1-inst_a-art_2-v3.txt"]
        let others = ["p3-inst_ab-art_1-v1.png", "e1-inst_a-2-art_1-v1.txt", "p3-inst_a-art_b-art_1-v1.png", "p3-inst_b-art_1-v1.png"]
        for name in mine + others { try Data("x".utf8).write(to: folder.appendingPathComponent(name)) }
        ArtifactPreviews(folder: folder).forget(instanceId: "inst_a")
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)), Set(others))
    }

    func testFirstLinesGoWithTheirInstance() async throws {
        let previews = ArtifactPreviews(folder: folder)
        let plan = ArtifactCard(artifact_id: "art_1", title: "Plan", kind: "markdown", version: 1)
        let kept = await previews.excerpt(for: plan, gateway: gateway, profileId: "default")
        XCTAssertEqual(kept, "# Plan")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["e1-\(host.instanceId)-art_1-v1.txt"])
        previews.forget(instanceId: host.instanceId)
        await gateway.forgetHost()
        _ = await previews.excerpt(for: plan, gateway: gateway, profileId: "default")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    func testADrawingNoCardWaitsForIsSkipped() async throws {
        let previews = ArtifactPreviews(folder: folder, looks: 10)
        let gateway = gateway!
        func ask(_ id: String, _ kind: String) -> Task<UIImage?, Never> {
            Task { await previews.image(for: ArtifactCard(artifact_id: id, title: id, kind: kind, version: 1), gateway: gateway, profileId: "default") }
        }
        let first = ask("art_flow", "mermaid")
        try await Task.sleep(for: .milliseconds(100))
        let passed = ask("art_page", "html")
        try await Task.sleep(for: .milliseconds(100))
        passed.cancel()  // scrolled past while the first was being drawn
        _ = await first.value
        let picture = await passed.value
        XCTAssertNil(picture)
        let kept = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertFalse(kept.contains { $0.contains("art_page") })
    }

    func testVersionOneIsNotCompared() {
        XCTAssertFalse(ArtifactChanges.comparing(true, shown: 1), "nothing before it: it keeps its line tools")
        XCTAssertTrue(ArtifactChanges.comparing(true, shown: 2))
        XCTAssertFalse(ArtifactChanges.comparing(false, shown: 2))
        XCTAssertFalse(ArtifactChanges.comparing(true, shown: nil))
    }

    func testDraftsKeepTheirVersionAndOldOnesStillLoad() throws {
        let comment = ReviewComment(lineStart: 5, lineEnd: 6, quote: "a\nb", comment: "Tidy this", id: "c1")
        let old = try JSONDecoder().decode(CommentDrafts.self, from: JSONEncoder().encode(ReviewDraft([comment])))
        XCTAssertEqual(old.drafts, [CommentDraft(comment: comment, version: nil)])
        XCTAssertNil(old.note)
        let new = CommentDrafts([CommentDraft(comment: comment, version: 2)], note: "Nearly there")
        let back = try JSONDecoder().decode(CommentDrafts.self, from: JSONEncoder().encode(new))
        XCTAssertEqual(back.drafts.first?.version, 2)
        XCTAssertEqual(back.note, "Nearly there")
        XCTAssertEqual(back.drafts.first?.madeOn(otherThan: 3), 2)
        XCTAssertNil(back.drafts.first?.madeOn(otherThan: 2))

        var drafts = back.drafts
        var target = CommentTarget(drafts[0])
        target.text = "Tidy"
        drafts.keep(target, text: target.text)
        XCTAssertEqual(drafts.first?.version, 2, "changing the words doesn't move it to another version")
        drafts.keep(CommentTarget(id: "c2", start: 1, end: 1, quote: "", version: 3, text: "", isNew: true), text: "Title?")
        XCTAssertEqual(drafts.map(\.id), ["c2", "c1"], "in line order")
    }

    func testTheReviewSaysWhichVersionItIsAbout() {
        func draft(_ line: Int, _ version: Int?) -> CommentDraft {
            CommentDraft(comment: ReviewComment(lineStart: line, lineEnd: line, quote: "", comment: "x"), version: version)
        }
        XCTAssertEqual(ArtifactWords.reviewNote("", on: [draft(1, 2), draft(4, 2)]), "Comments made on version 2.")
        XCTAssertEqual(ArtifactWords.reviewNote(" Nice \n", on: [draft(1, 2)]), "Nice\n\nComments made on version 2.")
        XCTAssertEqual(ArtifactWords.reviewNote("", on: [draft(1, 2), draft(4, 3), draft(6, 2)]),
                       "Comments made on version 2 (line 1, line 6) and version 3 (line 4).")
        XCTAssertEqual(ArtifactWords.reviewNote("Nice", on: [draft(1, nil)]), "Nice", "an older draft's version isn't known")
        XCTAssertEqual(ArtifactWords.reviewNote("", on: [draft(1, nil), draft(4, 3)]), "Comments made on version 3 (line 4).")
    }
}
