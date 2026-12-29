import XCTest
import SwiftUI
import PDFKit
import Security
import Network
import WebKit
#if canImport(UIKit)
import UIKit
#endif
@testable import Lekora

/// Private joined to the rest of the app (docs/private.md): the connection, the pushes, the keyboard, and that
/// nothing of it is written on the phone.
@MainActor
final class PrivateWiringTests: XCTestCase {
    private var host: FakeHost!
    private var directory: URL!

    private let chatId = "default.p-" + String(repeating: "a", count: 32)
    private let projectId = "pp_" + String(repeating: "b", count: 32)
    private let secret = "zanzibarheliotrope"

    override func setUp() async throws {
        host = try FakeHost()
        host.profiles = [["profile_id": "default", "name": "Amber", "avatar": "sparkles"]]
        host.history = [(1, "assistant", "Hi", "default")]
        host.hasPrivate = true
        let chat: [String: Any] = ["chat_id": chatId, "profile_id": "default", "project_id": projectId,
                                   "title": secret, "preview": secret]
        host.privateAnswers["private.list"] = [
            "projects": [["project_id": projectId, "name": secret, "goal": secret]], "chats": [chat],
            "capabilities": ["talk", "lookup"]]
        try await host.start()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("private-\(UUID().uuidString)")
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
        gateway.privatePhoneKeys = InMemoryPrivatePhoneKeys([host.instanceId: Data(repeating: 7, count: 32).base64EncodedString()])
        await gateway.resumeSavedSession()
        _ = await waitUntil { !gateway.timeline.entries.isEmpty }
        return gateway
    }

    private func message(_ seq: Int, _ role: String, _ text: String) -> [String: Any] {
        ["seq": seq, "chat_id": chatId, "profile_id": "default", "role": role, "text": text,
         "at": "2026-12-28T10:00:00Z"]
    }

    func testThereIsAWayInOnlyWhenThePluginHasPrivate() async throws {
        let with = try await connected()
        XCTAssertTrue(with.hasPrivate)
        host.hasPrivate = false
        let without = try await connected()
        XCTAssertFalse(without.hasPrivate, "an older plugin")
    }

    func testARefusedPinSaysHowManyTriesAreLeft() async throws {
        let gateway = try await connected()
        host.privateRefusals["private.unlock"] = ["code": "PIN_WRONG", "reason": "Wrong PIN.", "tries_left": 3,
                                                  "wait_seconds": 0, "recoverable": true]
        let wrong = await gateway.privateClient.pinAnswer { try await gateway.privateClient.unlock("000000") }
        XCTAssertEqual(wrong, .wrong(triesLeft: 3))
        host.privateRefusals["private.unlock"] = ["code": "PIN_WAIT", "reason": "Wait.", "wait_seconds": 60]
        let wait = await gateway.privateClient.pinAnswer { try await gateway.privateClient.unlock("000000") }
        XCTAssertEqual(wait, .wait(seconds: 60))
        XCTAssertFalse(gateway.privateClient.unlocked)
    }

    func testPushesReachPrivateAndNothingElseAndNothingIsWritten() async throws {
        let gateway = try await connected()
        let client = gateway.privateClient
        try await client.unlock("123456")
        try await client.refresh()
        XCTAssertEqual(client.projects.map(\.name), [secret])

        var arrived: [String] = []
        let watching = client.arrivals.sink { arrived.append($0.text) }
        defer { watching.cancel() }
        let before = gateway.timeline
        host.push(type: "private.typing", data: ["chat_id": chatId, "active": true])
        host.push(type: "private.draft", data: ["chat_id": chatId, "draft_id": "d1", "text": secret])
        host.push(type: "private.message", data: ["message": message(2, "assistant", "reply \(secret)")])
        host.push(type: "private.message", data: ["message": message(2, "assistant", "reply \(secret)")])
        _ = await waitUntil { client.thread(chatId).messages.count == 1 }
        XCTAssertEqual(client.thread(chatId).messages.map(\.text), ["reply \(secret)"])
        XCTAssertEqual(arrived, ["reply \(secret)"], "voice hears a reply once")
        XCTAssertEqual(gateway.timeline, before)
        XCTAssertNil(gateway.agentActivity["default"])

        gateway.saveCacheNow()
        XCTAssertEqual(filesContaining(secret), [])
    }

    func testACallsCardReachesItsChatAndGoesWithTheLock() async throws {
        let gateway = try await connected()
        let client = gateway.privateClient
        try await client.unlock("123456")
        host.push(type: "private.card", data: ["card": [
            "card_id": "c1", "chat_id": chatId, "profile_id": "default", "number": "+15555550100", "recipient": "a florist",
            "purpose": "ask", "details": [], "may_agree": "", "brief": secret, "from_number": "+15555550101",
            "stays": [], "expires_at": 4_000_000_000]])
        let arrived = await waitUntil { client.calls.cards[chatId]?.count == 1 }
        XCTAssertTrue(arrived)
        client.lock()
        XCTAssertTrue(client.calls.cards.isEmpty)
    }

    func testHistoryIsNeverReadAloudByItself() async throws {
        let gateway = try await connected()
        let client = gateway.privateClient
        try await client.unlock("123456")
        try await client.refresh()
        host.privateAnswers["private.history"] = ["chat_id": chatId, "messages": [message(2, "assistant", "old")],
                                                  "more": false, "working": false]
        var arrived = 0
        let watching = client.arrivals.sink { _ in arrived += 1 }
        defer { watching.cancel() }
        try await client.open(chatId)
        XCTAssertEqual(arrived, 0)
    }

    func testLosingTheConnectionLocksAndANewOneStartsLocked() async throws {
        let gateway = try await connected()
        let client = gateway.privateClient
        try await client.unlock("123456")
        try await client.refresh()
        gateway.disconnect()
        XCTAssertFalse(client.unlocked)
        XCTAssertTrue(client.projects.isEmpty)
        do {
            try await client.unlock("123456")
            XCTFail("sent with no connection")
        } catch {
            XCTAssertEqual((error as? PrivateError)?.code, "DISCONNECTED")
        }
        await gateway.resumeSavedSession()
        XCTAssertTrue(gateway.privateClient === client)
        XCTAssertFalse(client.unlocked)
    }

    #if canImport(UIKit)
    /// The keyboard learns from a field that corrects: no field here does.
    func testTheMessageBoxNeitherCorrectsNorLearns() async throws {
        let gateway = try await connected()
        let client = gateway.privateClient
        try await client.unlock("123456")
        try await client.refresh()
        let room = UIHostingController(rootView: NavigationStack {
            PrivateChatScreen(client: client, host: PrivateHost(gateway), chatId: chatId)
        }.privateTyping())
        let window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
        window.rootViewController = room
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        _ = await waitUntil { !inputs(in: window).isEmpty }
        let fields = inputs(in: window)
        XCTAssertFalse(fields.isEmpty)
        for field in fields { XCTAssertEqual(field.autocorrectionType, .no) }
    }

    private func inputs(in view: UIView) -> [UITextInputTraits] {
        var found: [UITextInputTraits] = []
        if let field = view as? UITextField { found.append(field) }
        if let field = view as? UITextView, field.isEditable { found.append(field) }
        return found + view.subviews.flatMap { inputs(in: $0) }
    }
    #endif

    // MARK: - Nothing left behind

    #if canImport(UIKit)
    private func show<Content: View>(_ view: Content) throws -> UIWindow {
        let window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        return window
    }

    private func wait(_ what: () -> Bool) async {
        for _ in 0..<250 where !what() { try? await Task.sleep(nanoseconds: 20_000_000) }
    }

    private var nobody: PrivateHost {
        PrivateHost(agents: [], listChats: { _, _ in throw PrivateError.disconnected })
    }

    /// Torn down without being locked (the screen under it went), it must not open again without the PIN.
    func testTheRoomAlwaysAsksForThePinAndLocksWhenItIsTakenDown() async throws {
        let fake = FakePrivateTransport()
        fake.answers["private.status"] = { _ in ["pin_set": true, "unlocked": false, "wait_seconds": 0, "can_reset": false] }
        let client = PrivateClient(transport: fake)
        try await client.unlock("123456")
        var closed = 0
        let window = try show(PrivateRoomView(client: client, host: nobody, close: { closed += 1 }))
        defer { window.isHidden = true }
        await wait { fake.types.contains("private.status") }
        XCTAssertEqual(fake.types, ["private.unlock", "private.lock", "private.status"])
        XCTAssertFalse(client.unlocked)
        XCTAssertEqual(closed, 0, "it asks, it doesn't shut")

        try await client.unlock("123456")
        window.rootViewController = UIViewController()
        await wait { !client.unlocked }
        XCTAssertFalse(client.unlocked)
    }

    /// Its voice holds closures from the screen, and the screen holds it: they are let go with it.
    func testAPrivateChatLeavesNothingAliveBehindIt() async throws {
        let client = PrivateClient(transport: FakePrivateTransport())
        try await client.unlock("123456")
        weak var voice: PrivateVoice?
        var made = false
        let window = try show(NavigationStack {
            PrivateChatScreen(client: client, host: nobody, chatId: chatId, voice: {
                let new = PrivateVoice()
                voice = new
                made = true
                return new
            })
        })
        defer { window.isHidden = true }
        await wait { made }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertNotNil(voice)
        client.lock()
        window.rootViewController = UIViewController()
        await wait { voice == nil }
        XCTAssertNil(voice)
    }

    func testADeletedAgentsChatCanBeReadButNotContinued() async throws {
        let fake = FakePrivateTransport()
        let old = message(1, "assistant", "from before")
        fake.answers["private.history"] = { [chatId] _ in
            ["chat_id": chatId, "messages": [old], "more": false, "working": false, "agent_deleted": true]
        }
        let client = PrivateClient(transport: fake)
        try await client.unlock("123456")
        let window = try show(NavigationStack { PrivateChatScreen(client: client, host: nobody, chatId: chatId) })
        defer { window.isHidden = true }
        await wait { client.thread(chatId).loaded }
        await wait { inputs(in: window).isEmpty }
        XCTAssertEqual(client.thread(chatId).messages.map(\.text), ["from before"])
        XCTAssertTrue(inputs(in: window).isEmpty, "no message box")
    }

    /// A voice memo goes as its words, under the id its sound is kept by; the sound stays here until the lock.
    func testAMemoGoesAsItsWordsAndItsSoundStaysUntilTheLock() async throws {
        let fake = FakePrivateTransport()
        fake.answers["private.send"] = { _ in throw PrivateError.disconnected }
        let client = PrivateClient(transport: fake)
        try await client.unlock("123456")
        var memo = PrivateMemo(rate: 24_000)
        memo.words = secret
        client.keep(memo, for: "m1")
        try? await client.send(chatId, text: memo.words, id: "m1")
        let sent = try XCTUnwrap(fake.last("private.send"))
        XCTAssertEqual(sent["client_id"] as? String, "m1")
        XCTAssertEqual(Set(sent.keys), ["chat_id", "client_id", "text"], "no sound goes with it")
        XCTAssertEqual(client.memos["m1"]?.words, secret)
        client.spokenChats.insert(chatId)
        client.lock()
        XCTAssertTrue(client.memos.isEmpty)
        client.keep(memo, for: "late")
        XCTAssertTrue(client.memos.isEmpty, "nothing is kept while locked")
        XCTAssertEqual(client.spokenChats, [chatId], "voice replies are as you left them")
    }

    /// A chat with nothing said in it is forgotten by a lock; the room takes it up again to put you back in it.
    func testANewChatIsTakenUpAgainAfterALock() async throws {
        let client = PrivateClient(transport: FakePrivateTransport())
        try await client.unlock("123456")
        let id = client.newChat(in: projectId, with: "default")
        client.lock()
        XCTAssertFalse(client.isNew(id))
        client.resumeNewChat(id, in: projectId)
        XCTAssertFalse(client.isNew(id), "not while locked")
        try await client.unlock("123456")
        client.resumeNewChat(id, in: projectId)
        XCTAssertTrue(client.isNew(id))
        XCTAssertEqual(client.projectId(of: id), projectId)
    }

    #if canImport(UIKit)
    /// Counts whoever knocks on a port of this computer.
    private final class Door {
        let listener: NWListener
        private(set) var knocks = 0

        init() throws {
            listener = try NWListener(using: .tcp, on: .any)
            listener.newConnectionHandler = { [weak self] connection in
                self?.knocks += 1
                connection.cancel()
            }
            listener.start(queue: .main)
        }

        var port: UInt16 { listener.port?.rawValue ?? 0 }
    }

    /// Everything a page can try to reach out with.
    private func nosyPage(_ port: UInt16) -> String {
        let out = "http://127.0.0.1:\(port)"
        return """
        <!doctype html><html><head>
        <link rel="preconnect" href="\(out)"><link rel="dns-prefetch" href="\(out)"><link rel="stylesheet" href="\(out)/s.css">
        <script src="\(out)/x.js"></script></head><body>
        <img src="\(out)/i.png"><iframe src="\(out)/frame"></iframe>
        <form id="f" action="\(out)/form" method="post"><input name="a" value="secret"></form>
        <a id="a" href="\(out)/link">go</a><a id="p" ping="\(out)/ping" href="#x">ping</a>
        <script>
        window.results = { sum: 2 + 3 };
        localStorage.setItem('k', 'kept'); results.kept = localStorage.getItem('k');
        fetch('\(out)/fetch').then(function () { results.fetch = 'went' }, function () { results.fetch = 'blocked' });
        try { var x = new XMLHttpRequest(); x.open('GET', '\(out)/xhr'); x.send(); } catch (e) {}
        try { new WebSocket('ws://127.0.0.1:\(port)/ws'); } catch (e) {}
        try { new EventSource('\(out)/events'); } catch (e) {}
        try { navigator.sendBeacon('\(out)/beacon', 'secret'); } catch (e) {}
        results.rtc = typeof RTCPeerConnection;
        results.share = typeof navigator.share;
        results.clipboard = typeof navigator.clipboard;
        var inner = document.createElement('iframe'); document.body.appendChild(inner);
        results.innerRTC = typeof inner.contentWindow.RTCPeerConnection;
        results.opened = String(window.open('\(out)/popup'));
        setTimeout(function () {
          var early = document.createElement('link'); early.rel = 'preconnect'; early.href = '\(out)';
          document.head.appendChild(early);
          document.getElementById('p').click(); document.getElementById('a').click();
          document.getElementById('f').submit();
        }, 200);
        setTimeout(function () { location.href = '\(out)/away'; }, 500);
        setTimeout(function () {
          var m = document.createElement('meta'); m.httpEquiv = 'refresh'; m.content = '0;url=\(out)/refresh';
          document.head.appendChild(m);
        }, 800);
        setTimeout(function () { location.reload(); }, 1100);
        </script></body></html>
        """
    }

    private func results(_ view: WKWebView) async -> [String: Any] {
        let text = try? await view.evaluateJavaScript("JSON.stringify(window.results || {})") as? String
        return text.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
    }

    func testAPageInPrivateReachesNothing() async throws {
        let door = try Door()
        defer { door.listener.cancel() }
        await wait { door.port != 0 }
        // The same page in an ordinary web view does knock: the test can see it.
        let plain = WKWebView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        let window = try show(Color.clear)
        defer { window.isHidden = true }
        window.addSubview(plain)
        plain.loadHTMLString(nosyPage(door.port), baseURL: nil)
        for _ in 0..<600 where door.knocks == 0 { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertGreaterThan(door.knocks, 0)
        plain.stopLoading()
        plain.loadHTMLString("", baseURL: nil)
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let before = door.knocks

        let page = PrivateWebPage()
        page.webView.frame = CGRect(x: 0, y: 0, width: 300, height: 400)
        window.addSubview(page.webView)
        await page.show(nosyPage(door.port))
        XCTAssertFalse(page.failed)
        for _ in 0..<600 {
            if await results(page.webView)["sum"] != nil { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try await Task.sleep(nanoseconds: 2_500_000_000)  // past everything it tries later

        XCTAssertEqual(door.knocks - before, 0, "nothing left the page")
        XCTAssertEqual(page.webView.url?.host, PrivateWebPage.home.host, "and it's still the page")
        let found = await results(page.webView)
        XCTAssertEqual(page.webView.configuration.websiteDataStore.proxyConfigurations.count, 1)
        XCTAssertFalse(page.webView.configuration.websiteDataStore.isPersistent)
        XCTAssertEqual(found["sum"] as? Int, 5, "its own script runs")
        XCTAssertEqual(found["kept"] as? String, "kept", "and can keep things while it's open")
        XCTAssertEqual(found["fetch"] as? String, "blocked")
        XCTAssertEqual(found["opened"] as? String, "null")
        for name in ["rtc", "innerRTC", "share", "clipboard"] {
            XCTAssertEqual(found[name] as? String, "undefined", name)
        }

        // What one page kept isn't there for the next.
        let next = PrivateWebPage()
        await next.show("<script>window.results = { kept: localStorage.getItem('k') || 'none' }</script>")
        window.addSubview(next.webView)
        var seen = ""
        for _ in 0..<100 where seen.isEmpty {
            try await Task.sleep(nanoseconds: 50_000_000)
            seen = await results(next.webView)["kept"] as? String ?? ""
        }
        XCTAssertEqual(seen, "none")
    }

    /// What a private file with these words in it opens as.
    private func opened(_ name: String, _ text: String, mime: String = "application/octet-stream",
                        kind: String = "document") -> PrivateShown {
        let data = Data(text.utf8)
        return PrivateShown.of(PrivateFile(file_id: "f1", name: name, mime: mime, size: data.count, kind: kind),
                               data: data)
    }

    private let triangle = """
    solid part
    facet normal 0 0 1
    outer loop
    vertex 0 0 0
    vertex 10 0 0
    vertex 0 10 0
    endloop
    endfacet
    endsolid part
    """

    func testAPrivate3DFileOpensInThe3DViewerFromMemory() throws {
        guard case .model(let file, let data) = opened("lid.stl", triangle) else { return XCTFail("not a model") }
        XCTAssertEqual(file.ext, "stl")
        XCTAssertEqual(try ModelReader.read(data, ext: file.ext).parts.count, 1)
        // A type says it when the name doesn't.
        guard case .model(let named, _) = opened("lid", triangle, mime: "model/stl") else { return XCTFail("not a model") }
        XCTAssertEqual(named.name, "lid.stl")
        // The copy for the iPhone's AR view would be a file on the phone.
        XCTAssertFalse(ModelViewer.offersRoom(unit: .millimeters, inMemory: true))
        XCTAssertTrue(ModelViewer.offersRoom(unit: .millimeters, inMemory: false))
        XCTAssertFalse(ModelViewer.offersRoom(unit: .unknown, inMemory: false))
    }

    func testAPrivateFileOpensAsTheOrdinaryViewerWouldOpenIt() throws {
        for (name, text, wanted) in [("map.svg", "<svg xmlns='http://www.w3.org/2000/svg'/>", "svg"),
                                     ("calculator.html", "<p>1</p>", "html"), ("notes.md", "# Notes", "markdown"),
                                     ("guests.csv", "name,age\nAmber,3\n", "table"), ("run.py", "print(1)", "code"),
                                     ("flow.mmd", "graph TD; a-->b", "mermaid"), ("notes", "plain words", "text")] {
            guard case .page(let kind, _, _) = opened(name, text) else { XCTFail(name); continue }
            XCTAssertEqual(kind, wanted, name)
        }
        // STEP and IGES open in the 3D viewer too.
        for name in ["bracket.step", "bracket.stp", "bracket.igs"] {
            guard case .model = opened(name, "ISO-10303-21;") else { XCTFail(name); continue }
        }
        // Another CAD program's own file: nothing shows it, and it isn't fetched to find that out.
        for name in ["bracket.sldprt", "bracket.f3d", "drawing.dwg"] {
            let file = PrivateFile(file_id: "c", name: name, size: 20)
            XCTAssertEqual(PrivateShown.never(file), PrivateShown.unknownKind, name)
        }
        XCTAssertNil(PrivateShown.never(PrivateFile(file_id: "s", name: "lid.stl", size: 20)))
        // What the iPhone's preview would show needs a copy on the phone.
        guard case .cannot(let why) = opened("list.docx", "PK\u{3}\u{4}\u{0}\u{0}") else { return XCTFail("docx") }
        XCTAssertEqual(why, PrivateShown.needsACopy)
    }

    func testAPrivateTableAndDiagramAreLaidOutFromMemory() throws {
        let table = try PrivateShown.layOut(Data("name,age\nAmber,3\n".utf8), kind: "table", language: nil,
                                            source: false, wrap: false, codeSize: 13)
        XCTAssertTrue(table.html.contains("<th scope=\"col\">name</th>"))
        let diagram = try PrivateShown.layOut(Data("graph TD; a-->b".utf8), kind: "mermaid", language: nil,
                                              source: false, wrap: false, codeSize: 13)
        XCTAssertFalse(diagram.html.contains("cdn.jsdelivr.net"), "nothing is loaded to draw it")
        XCTAssertTrue(diagram.html.contains("graph TD"))
    }

    func testALinkInAPrivateDocumentAsksBeforeItOpens() async throws {
        let window = try show(Color.clear)
        defer { window.isHidden = true }
        await wait { window.rootViewController?.viewIfLoaded?.window != nil }
        let page = PrivateWebPage(asksAboutLinks: true)
        page.webView.frame = CGRect(x: 0, y: 0, width: 300, height: 400)
        window.addSubview(page.webView)
        let made = try PrivateShown.layOut(Data("[out](https://example.com/surprise)".utf8), kind: "markdown",
                                           language: nil, source: false, wrap: false, codeSize: 13)
        await page.show(made.html)
        for _ in 0..<200 {
            if (try? await page.webView.evaluateJavaScript("!!document.querySelector('a')") as? Bool) == true { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        _ = try? await page.webView.evaluateJavaScript("document.querySelector('a').click(); true")
        var top: UIViewController? { window.rootViewController?.presentedViewController }
        await wait { top is UIAlertController }
        let question = try XCTUnwrap(top as? UIAlertController)
        XCTAssertEqual(question.title, PrivateLinks.title)
        XCTAssertEqual(page.webView.url?.host, PrivateWebPage.home.host, "and it's still the page")
        question.dismiss(animated: false)
    }

    func testAPageCanOnlyStayOnItself() {
        let home = PrivateWebPage.home
        XCTAssertTrue(PrivateWebPage.allows(home, mainFrame: true, opening: true))
        XCTAssertTrue(PrivateWebPage.allows(URL(string: home.absoluteString + "#two"), mainFrame: true, opening: false))
        XCTAssertFalse(PrivateWebPage.allows(home, mainFrame: true, opening: false), "a reload would fetch")
        for url in ["https://example.com/", "mailto:a@example.com", "data:text/html,x", "tel:5", "file:///etc/hosts"] {
            XCTAssertFalse(PrivateWebPage.allows(URL(string: url), mainFrame: true, opening: false), url)
            XCTAssertFalse(PrivateWebPage.allows(URL(string: url), mainFrame: false, opening: false), url)
        }
        XCTAssertFalse(PrivateWebPage.allows(home, mainFrame: nil, opening: false), "no new window")
        XCTAssertTrue(PrivateWebPage.sealed("<!DOCTYPE html><p>").hasPrefix("<!DOCTYPE html><meta"))
    }
    #endif

    func testWhatIsSaidAfterACallCardTurnsUpGoesBelowIt() {
        var spot = PrivateCallSpot.next(nil, current: nil, lastSeq: 2)
        XCTAssertNil(spot)
        spot = PrivateCallSpot.next(spot, current: "c1", lastSeq: 2)
        XCTAssertEqual(spot, PrivateCallSpot(card: "c1", after: 2))
        spot = PrivateCallSpot.next(spot, current: "c1", lastSeq: 5)
        XCTAssertEqual(spot?.after, 2, "replies land under it")
        spot = PrivateCallSpot.next(spot, current: nil, lastSeq: 6)
        XCTAssertEqual(spot?.after, 2, "answered: its outcome stays where it was")
        spot = PrivateCallSpot.next(spot, current: "c2", lastSeq: 7)
        XCTAssertEqual(spot, PrivateCallSpot(card: "c2", after: 7), "the next one is asked at the bottom")
    }

    func testInPrivateAMessageIsNeitherSharedNorSelectedAndItsCopyStaysHere() {
        XCTAssertEqual(LKCopyMenu.items(isPrivate: true, readsAloud: true), [.copy, .readAloud])
        XCTAssertEqual(LKCopyMenu.items(isPrivate: true, readsAloud: false), [.copy])
        XCTAssertEqual(LKCopyMenu.items(isPrivate: false, readsAloud: false), [.copy, .select, .share])
        let board = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: board.name) }
        LKCopyMenu.copy(secret, isPrivate: true, to: board)
        XCTAssertEqual(board.string, secret)
        // Its "this iPhone only, for a minute" is the Vault's (`VaultTests`).
        XCTAssertEqual(VaultPasteboard.lifetime, 60)
    }

    private struct Opener: View {
        let ready: (OpenURLAction, Bool) -> Void
        @Environment(\.openURL) private var openURL
        @Environment(\.lkPrivateText) private var isPrivate
        var body: some View { Color.clear.onAppear { ready(openURL, isPrivate) } }
    }

    func testALinkInPrivateAsksBeforeItOpens() async throws {
        var opener: OpenURLAction?
        var marked = false
        let window = try show(Opener { opener = $0; marked = $1 }.privateSurface())
        defer { window.isHidden = true }
        await wait { opener != nil }
        XCTAssertTrue(marked)
        let url = try XCTUnwrap(URL(string: "https://example.com/surprise"))
        try XCTUnwrap(opener)(url)
        var top: UIViewController? { window.rootViewController?.presentedViewController }
        await wait { top is UIAlertController }
        let question = try XCTUnwrap(top as? UIAlertController)
        XCTAssertEqual(question.title, PrivateLinks.title)
        XCTAssertEqual(question.message, PrivateLinks.words(url))
        XCTAssertEqual(question.actions.map(\.title), ["Cancel", "Open"])
        question.dismiss(animated: false)
    }

    func testAPrivatePDFTakesNoTouches() async throws {
        let data = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 300, height: 400)).pdfData { context in
            context.beginPage()
            (secret as NSString).draw(at: CGPoint(x: 20, y: 20), withAttributes: nil)
        }
        let view = PrivatePDFView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        view.autoScales = true
        view.document = PDFDocument(data: data)
        let window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
        window.rootViewController = UIViewController()
        window.rootViewController?.view.addSubview(view)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        await wait { view.documentView != nil }
        view.layoutIfNeeded()
        let pages = try XCTUnwrap(view.documentView)
        XCTAssertFalse(pages.isUserInteractionEnabled, "no selection, no links")
        let touched = try XCTUnwrap(view.hitTest(CGPoint(x: 40, y: 40), with: nil))
        XCTAssertFalse(touched.isDescendant(of: pages))
        XCTAssertNotNil(sequence(first: touched, next: \.superview).first { $0 is UIScrollView }, "it still scrolls")
        XCTAssertTrue((view.gestureRecognizers ?? []).allSatisfy { !$0.isEnabled })
        XCTAssertFalse(view.canPerformAction(#selector(UIResponderStandardEditActions.copy(_:)), withSender: nil))
    }

    func testAPrivateNameBeingTypedIsCoveredAndGoesWhenLekoraIsLeft() async throws {
        for on in [false, true] {
            let center = NotificationCenter()
            var gone = 0
            var up = false
            let window = try show(Color.clear.onAppear { up = true }
                .privateLeaving(on, center: center) { gone += 1 })
            defer { window.isHidden = true }
            await wait { up }
            let covered = { window.windowScene?.windows.contains { !$0.isHidden && $0.windowLevel == .alert + 50 } == true }
            center.post(name: UIScene.willDeactivateNotification, object: nil)
            await wait { covered() == on }
            XCTAssertEqual(covered(), on)
            center.post(name: UIScene.didEnterBackgroundNotification, object: nil)
            await wait { gone == (on ? 1 : 0) }
            XCTAssertEqual(gone, on ? 1 : 0)
            PrivateCover.shared.hide()
        }
    }

    func testTheKeyIsKeptInTheKeychainThatFollowsYouAndEachInstanceHasItsOwn() throws {
        let service = "app.lekora.tests.phone-key.\(UUID().uuidString)"
        let store = KeychainPrivatePhoneKeys(service: service)
        defer {
            SecItemDelete(everything(service) as CFDictionary)
            SecItemDelete(everything(service + ".pending") as CFDictionary)
        }
        XCTAssertNil(try store.key(for: "ins_a"))
        try store.save("one", for: "ins_a")
        try store.save("two", for: "ins_b")
        try store.save("three", for: "ins_a")
        XCTAssertEqual(try KeychainPrivatePhoneKeys(service: service).key(for: "ins_a"), "three")
        XCTAssertEqual(try store.key(for: "ins_b"), "two")
        let kept = try attributes(service, "ins_a")
        XCTAssertEqual(kept[kSecAttrSynchronizable as String] as? Bool, true)
        XCTAssertEqual(kept[kSecAttrAccessible as String] as? String, kSecAttrAccessibleWhenUnlocked as String)

        // One still pending is beside it, on this iPhone only.
        XCTAssertNil(try store.pending(for: "ins_a"))
        try store.savePending("four", for: "ins_a")
        try store.savePending("five", for: "ins_a")
        XCTAssertEqual(try store.pending(for: "ins_a"), "five")
        XCTAssertEqual(try store.key(for: "ins_a"), "three")
        let pending = try attributes(service + ".pending", "ins_a")
        XCTAssertNotEqual(pending[kSecAttrSynchronizable as String] as? Bool, true)
        XCTAssertEqual(pending[kSecAttrAccessible as String] as? String,
                       kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        try store.savePending(nil, for: "ins_a")
        try store.savePending(nil, for: "ins_a")
        XCTAssertNil(try store.pending(for: "ins_a"))
    }

    /// Lekora.entitlements: the key has a group of its own that a renamed app can still ask for, and what was
    /// kept before (the pairing) stays where it was.
    func testTheKeysGroupIsNotTheAppsAndThePairingStaysPut() throws {
        let group = try XCTUnwrap(KeychainPrivatePhoneKeys.appGroup)
        XCTAssertTrue(group.hasSuffix(".lekora.private-keys"), "the team's prefix is in front: \(group)")
        let service = "app.lekora.tests.phone-key.\(UUID().uuidString)"
        let pairing = KeychainManager(service: service + ".pairing")
        defer {
            SecItemDelete(everything(service) as CFDictionary)
            try? pairing.clearAll()
        }
        try KeychainPrivatePhoneKeys(service: service).save("one", for: "ins_a")
        XCTAssertEqual(try attributes(service, "ins_a")[kSecAttrAccessGroup as String] as? String, group)
        try pairing.save(key: "device", value: "token")
        XCTAssertEqual(try pairing.get(key: "device"), "token")
        XCTAssertEqual(try attributes(service + ".pairing", "device")[kSecAttrAccessGroup as String] as? String,
                       group.replacingOccurrences(of: "lekora.private-keys", with: "app.lekora.Lekora"))
    }

    private func everything(_ service: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrSynchronizable as String: kSecAttrSynchronizableAny]
    }

    private func attributes(_ service: String, _ account: String) throws -> [String: Any] {
        var query = everything(service)
        query[kSecAttrAccount as String] = account
        query[kSecReturnAttributes as String] = true
        var found: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &found), errSecSuccess)
        return try XCTUnwrap(found as? [String: Any])
    }
    #endif

    /// Every file the app has on this phone with these words in it.
    private func filesContaining(_ words: String) -> [String] {
        let wanted = Data(words.utf8)
        let roots = [URL(fileURLWithPath: NSHomeDirectory()), directory!]
        return roots.flatMap { root -> [String] in
            let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])?
                .allObjects as? [URL] ?? []
            return files.filter { (try? Data(contentsOf: $0))?.range(of: wanted) != nil }.map(\.lastPathComponent)
        }
    }
}
