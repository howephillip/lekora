import XCTest
#if canImport(UIKit)
import UIKit
#endif
@testable import Lekora

/// The Vault (docs/vault.md, protocol.md §31): locked until you unlock it, nothing kept, and a password only
/// when you ask for one.
@MainActor
final class VaultTests: XCTestCase {
    private var host: FakeHost!
    private var authenticator: FakeAuthentication!
    private var pasteboard: FakePasteboard!
    private var cover: FakeCover!
    private var center: NotificationCenter!

    private let password = "s3cret-Lone-Star!"

    override func setUp() async throws {
        host = try FakeHost()
        host.profiles = [["profile_id": "default", "name": "Lauren", "avatar": "sparkles"],
                         ["profile_id": "coder", "name": "Atlas", "avatar": "sparkles"]]
        host.history = [(1, "assistant", "Hi", "default")]
        host.hasVault = true
        host.vaultSaved = [
            .init(profile: "default", handle: "h1", label: "www.sos.state.tx.us", website: "https://www.sos.state.tx.us",
                  username: "owner@example.com", password: password),
            .init(profile: "coder", handle: "h2", label: "www.sos.state.tx.us", website: "https://www.sos.state.tx.us",
                  username: "owner@example.com", password: password),
            .init(profile: "coder", handle: "c1", kind: "payment", label: "Business card", password: "4242424242424242"),
            .init(profile: "default", handle: "h3", label: "github.com", website: "https://github.com", username: "lekora",
                  password: "other"),
        ]
        try await host.start()
        authenticator = FakeAuthentication()
        pasteboard = FakePasteboard()
        cover = FakeCover()
        center = NotificationCenter()
    }

    override func tearDown() async throws {
        host.stop()
        host = nil
    }

    private func connected() async throws -> GatewayClient {
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default", "coder"], activeProfileId: "default").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.resumeSavedSession()
        _ = await waitUntil { !gateway.timeline.entries.isEmpty }
        return gateway
    }

    private func model(_ gateway: GatewayClient) -> VaultModel {
        VaultModel(gateway: gateway, authenticator: authenticator, pasteboard: pasteboard, cover: cover, center: center)
    }

    /// Unlocked, with the list read.
    private func opened() async throws -> VaultModel {
        let model = model(try await connected())
        await model.unlock()
        await model.load()
        return model
    }

    private func login(_ model: VaultModel, _ website: String = "https://www.sos.state.tx.us") throws -> VaultItem {
        try XCTUnwrap(model.items?.first { $0.website == website })
    }

    private func sent(_ type: String) -> [[String: Any]] {
        host.received(type: type).map { $0["data"] as? [String: Any] ?? [:] }
    }

    // MARK: - Where it shows

    func testTheMenuHasAVaultOnlyWhenHermesHasOne() async throws {
        let with = try await connected()
        XCTAssertTrue(with.hasVault)
        host.hasVault = false
        let without = try await connected()
        XCTAssertFalse(without.hasVault, "an older plugin, or a Hermes without a vault")
        XCTAssertEqual(SideMenuView.Place.vault("i").instance, "i")
        XCTAssertNotEqual(SideMenuView.Place.vault("i").id, SideMenuView.Place.mcp("i").id)
    }

    func testTheAppSaysWhyItUsesFaceID() {
        let why = Bundle.main.object(forInfoDictionaryKey: "NSFaceIDUsageDescription") as? String
        XCTAssertTrue(why?.contains("Vault") == true, "without this, Face ID ends the app")
    }

    // MARK: - The lock

    func testNothingIsAskedForWhileItsLocked() async throws {
        let model = model(try await connected())
        authenticator.answer = .cancelled
        await model.askFirstTime()
        await model.askFirstTime()
        XCTAssertEqual(authenticator.asked, 1, "asks by itself once, then waits for Unlock")
        XCTAssertFalse(model.isUnlocked)
        XCTAssertNil(model.lockProblem, "putting the question away isn't a failure")
        await model.load()
        XCTAssertNil(model.items)
        XCTAssertTrue(sent("vault.list").isEmpty)

        authenticator.answer = .failed
        await model.unlock()
        XCTAssertFalse(model.isUnlocked)
        XCTAssertNotNil(model.lockProblem)

        authenticator.answer = .noPasscode
        await model.unlock()
        XCTAssertFalse(model.isUnlocked)
        XCTAssertTrue(model.lockProblem?.contains("passcode") == true)

        authenticator.answer = .unlocked
        await model.unlock()
        await model.load()
        XCTAssertTrue(model.isUnlocked)
        XCTAssertNil(model.lockProblem)
        XCTAssertEqual(model.items?.count, 3)
    }

    func testAListIsReadAndNoPasswordComesWithIt() async throws {
        let model = try await opened()
        let both = try login(model)
        XCTAssertEqual(both.agents, ["default", "coder"])
        XCTAssertEqual(both.refs.map(\.handle), ["h1", "h2"])
        XCTAssertTrue(model.revealed.isEmpty)
        XCTAssertTrue(sent("vault.reveal").isEmpty)
        XCTAssertNil(host.received(type: "vault.list").first?["profile_id"], "these name their agents themselves")
    }

    func testAnAgentWhoseVaultCantBeReadIsNamed() async throws {
        host.vaultUnreadable = ["coder"]
        let model = try await opened()
        XCTAssertEqual(model.unreadable, ["coder"])
        XCTAssertEqual(try login(model).agents, ["default"])
        XCTAssertEqual(VaultText.unreadable(["Atlas"]), "Couldn't read the vault of Atlas, so what's only there isn't listed.")
    }

    #if canImport(UIKit)
    func testLeavingLekoraLocksItAndThrowsEverythingAway() async throws {
        let model = try await opened()
        try await model.show(try login(model))
        XCTAssertFalse(model.revealed.isEmpty)

        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        XCTAssertTrue(cover.shown, "covered before the app switcher takes its picture")
        XCTAssertTrue(model.isUnlocked, "only looking away, such as Control Centre, doesn't lock")
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertFalse(model.isUnlocked)
        XCTAssertNil(model.items)
        XCTAssertTrue(model.revealed.isEmpty)
        XCTAssertTrue(cover.shown)

        // Coming back asks again, by itself.
        authenticator.answer = .cancelled
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertFalse(cover.shown)
        let again = await waitUntil { self.authenticator.asked == 2 }
        XCTAssertTrue(again)
        XCTAssertFalse(model.isUnlocked)

        // Put away, it stays shut and doesn't ask over and over.
        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        XCTAssertFalse(cover.shown, "nothing to hide when it's locked")
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(authenticator.asked, 2)
    }

    func testAnAnswerThatComesAfterLeavingDoesntOpenIt() async throws {
        let model = model(try await connected())
        authenticator.waits = true
        let asking = Task { await model.unlock() }
        let up = await waitUntil { self.authenticator.asked == 1 }
        XCTAssertTrue(up)
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(authenticator.cancelled, 1)
        authenticator.finish(.unlocked)
        await asking.value
        XCTAssertFalse(model.isUnlocked)
    }

    func testWhatYouWereTypingIsStillThereAfterUnlocking() async throws {
        let model = try await opened()
        var draft = VaultDraft(agents: ["default"])
        (draft.website, draft.username, draft.password) = ("example.com", "me", "typed")
        model.draft = draft
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertFalse(model.isUnlocked, "the sheet only shows while unlocked")
        XCTAssertEqual(model.draft, draft, "in memory only, so you can go and copy a password")
    }
    #endif

    func testALockedVaultDoesNothing() async throws {
        let model = try await opened()
        let item = try login(model)
        model.lock()
        do {
            try await model.copyPassword(of: item)
            XCTFail("locked")
        } catch is VaultModel.Locked {}
        do {
            try await model.remove(item)
            XCTFail("locked")
        } catch is VaultModel.Locked {}
        model.copy("owner@example.com")
        XCTAssertTrue(pasteboard.copied.isEmpty)
        XCTAssertTrue(sent("vault.reveal").isEmpty)
        XCTAssertTrue(sent("vault.remove").isEmpty)
    }

    // MARK: - A password

    func testShowAsksForItAndHideForgetsIt() async throws {
        let model = try await opened()
        let item = try login(model)
        try await model.show(item)
        XCTAssertEqual(model.revealed[item.id]?.password, password)
        XCTAssertEqual(model.revealed[item.id]?.differs, false)
        let asked = try XCTUnwrap(sent("vault.reveal").first?["refs"] as? [[String: String]])
        XCTAssertEqual(asked, [["profile_id": "default", "handle": "h1"], ["profile_id": "coder", "handle": "h2"]])
        model.hide(item)
        XCTAssertTrue(model.revealed.isEmpty)
    }

    func testCopyAsksForItWithoutShowingIt() async throws {
        let model = try await opened()
        let item = try login(model)
        try await model.copyPassword(of: item)
        XCTAssertEqual(pasteboard.copied, [password])
        XCTAssertTrue(model.revealed.isEmpty, "copying doesn't put it on the screen")
        try await model.show(item)
        try await model.copyPassword(of: item)
        XCTAssertEqual(sent("vault.reveal").count, 2, "one on show isn't asked for again")
    }

    func testAgentsWithDifferentPasswordsAreSaid() async throws {
        host.vaultSaved[1].password = "not the same"
        let model = try await opened()
        let secret = try await model.copyPassword(of: try login(model))
        XCTAssertTrue(secret.differs)
        XCTAssertEqual(secret.password, password, "the first one's")
    }

    #if canImport(UIKit)
    func testACopyStaysOnThisPhoneForAMinute() {
        let now = Date()
        let options = VaultPasteboard.options(now: now)
        XCTAssertEqual(options[.localOnly] as? Bool, true)
        XCTAssertEqual(options[.expirationDate] as? Date, now.addingTimeInterval(60))

        let board = UIPasteboard.withUniqueName()
        VaultPasteboard(board: board).copy(password)
        XCTAssertEqual(board.string, password)
        UIPasteboard.remove(withName: board.name)
    }
    #endif

    func testAPasswordCantBePrintedByAccident() throws {
        let secret = VaultSecret(password: password, differs: false)
        let save = VaultSaveRequest(website: "https://a.example", username: "me", password: password, agents: ["default"])
        var draft = VaultDraft(agents: [])
        draft.password = password
        for thing in [secret, save, draft] as [Any] {
            var dumped = ""
            dump(thing, to: &dumped)
            for text in ["\(thing)", String(reflecting: thing), dumped] { XCTAssertFalse(text.contains(password), text) }
        }
    }

    func testWhatGoesWrongSaysWhyWithoutThePassword() async throws {
        let model = try await opened()
        let item = try login(model)
        host.vaultRefusal = ("VAULT_FAILED", "Couldn't open Lauren's vault. Nothing was changed.")
        do {
            try await model.show(item)
            XCTFail("refused")
        } catch {
            XCTAssertEqual(VaultText.problem(error), "Couldn't open Lauren's vault. Nothing was changed.")
            XCTAssertFalse(VaultText.isGone(error))
        }
        XCTAssertTrue(model.revealed.isEmpty)
        let garbled = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: password))
        XCTAssertFalse(VaultText.problem(garbled).contains(password))

        host.vaultSaved.removeAll { $0.handle == "h1" }
        do {
            try await model.show(item)
            XCTFail("gone")
        } catch {
            XCTAssertTrue(VaultText.isGone(error))
            XCTAssertEqual(VaultText.problem(error), VaultText.gone)
        }
        await model.load()
        XCTAssertEqual(model.current(of: item)?.refs.map(\.handle), ["h2"], "the same login, as it is now")
    }

    // MARK: - Changing it

    func testAddingOneForEveryone() async throws {
        let model = try await opened()
        var draft = VaultDraft(agents: ["default", "coder"])
        XCTAssertFalse(draft.ready)
        draft.website = "  Example.com/login?next=1 "
        draft.username = " me@example.com "
        XCTAssertFalse(draft.ready, "a new one needs a password")
        draft.password = " pass with spaces "
        let request = try XCTUnwrap(draft.request(instanceAgents: ["default", "coder"]))
        try await model.save(request, replacing: nil)
        let data = try XCTUnwrap(sent("vault.save").first)
        XCTAssertNil(data["refs"])
        XCTAssertNil(data["label"])
        XCTAssertEqual(data["website"] as? String, "Example.com/login?next=1", "as typed, so that page is checked")
        XCTAssertEqual(data["username"] as? String, "me@example.com")
        XCTAssertEqual(data["password"] as? String, " pass with spaces ", "a password is sent as typed")
        XCTAssertEqual(data["agents"] as? [String], ["default", "coder"])
        XCTAssertEqual(model.items?.count, 4)
        XCTAssertEqual(try login(model, "https://example.com").agents, ["default", "coder"])
    }

    func testChangingOneKeepsTheSavedPassword() async throws {
        let model = try await opened()
        let item = try login(model)
        var draft = VaultDraft(changing: item)
        XCTAssertEqual(draft.password, "", "editing doesn't fetch it")
        XCTAssertFalse(draft.changed)
        draft.agents = ["coder"]
        XCTAssertTrue(draft.changed)
        XCTAssertTrue(draft.ready)
        let saved = try await model.save(try XCTUnwrap(draft.request(instanceAgents: ["default", "coder"])), replacing: item)
        let data = try XCTUnwrap(sent("vault.save").first)
        XCTAssertNil(data["password"], "left out: the saved one stays")
        XCTAssertEqual((data["refs"] as? [[String: String]])?.map { $0["handle"] }, ["h1", "h2"])
        XCTAssertEqual(saved.agents, ["coder"])
        XCTAssertEqual(model.saved, .init(replaced: item.id, item: saved))
        XCTAssertEqual(model.items?.count, 3)
        XCTAssertTrue(sent("vault.reveal").isEmpty)
        XCTAssertEqual(host.vaultSaved.first { $0.username == "owner@example.com" }?.password, password)
    }

    func testAddingOneYouHaveChangesItOnlyForTheChosen() async throws {
        let model = try await opened()
        var draft = VaultDraft(agents: ["default"])
        (draft.website, draft.username, draft.password) = ("www.sos.state.tx.us", "owner@example.com", "new one")
        XCTAssertNotNil(VaultList.existing(draft, in: model.items ?? []), "the editor says so")
        XCTAssertTrue(draft.ready)
        let saved = try await model.save(try XCTUnwrap(draft.request(instanceAgents: ["default", "coder"])), replacing: nil)
        XCTAssertEqual(Set(saved.agents), ["default", "coder"], "the other agent keeps its own, in the same entry")
        XCTAssertEqual(model.items?.filter { $0.username == "owner@example.com" }.count, 1, "no doubles")
        XCTAssertEqual(host.vaultSaved.first { $0.profile == "coder" && $0.kind == "login" }?.password, password)
    }

    func testTheListIsReadAgainAfterASave() async throws {
        let model = try await opened()
        let item = try login(model, "https://github.com")
        var draft = VaultDraft(changing: item)
        (draft.website, draft.username) = ("www.sos.state.tx.us", "owner@example.com")
        let reads = sent("vault.list").count
        try await model.save(try XCTUnwrap(draft.request(instanceAgents: ["default", "coder"])), replacing: item)
        XCTAssertEqual(sent("vault.list").count, reads + 1)
        XCTAssertEqual(model.items?.filter(\.isLogin).count, 1, "it joined the one with that website and user name")
    }

    func testAChangeSentAgainAfterALostAnswerIsntCalledAFailure() async throws {
        let model = try await opened()
        let item = try login(model)
        var draft = VaultDraft(changing: item)
        draft.password = "new one"
        let request = try XCTUnwrap(draft.request(instanceAgents: ["default", "coder"]))
        _ = try await model.gateway.vaultSave(request)  // done, but say the phone never heard
        do {
            try await model.save(request, replacing: item)
            XCTFail("its refs are old")
        } catch {
            XCTAssertTrue(VaultText.isGone(error))
        }
        XCTAssertTrue(VaultText.goneSaving.contains("may already be saved"))
        await model.load()
        XCTAssertNotNil(model.current(of: item), "found again by website and user name")
        XCTAssertNotEqual(model.current(of: item)?.id, item.id)
    }

    func testRemovingOne() async throws {
        let model = try await opened()
        let card = try XCTUnwrap(model.items?.first { $0.kind == "payment" })
        try await model.remove(card)
        XCTAssertEqual(sent("vault.remove").first?["refs"] as? [[String: String]], [["profile_id": "coder", "handle": "c1"]])
        XCTAssertEqual(model.items?.count, 2)
        XCTAssertFalse(host.vaultSaved.contains { $0.handle == "c1" })
    }

    // MARK: - The list and its words

    private func item(_ kind: String = "login", _ label: String = "", website: String? = nil, username: String? = nil,
                      agents: [String] = ["default"]) -> VaultItem {
        VaultItem(kind: kind, label: label, website: website, username: username,
                  refs: agents.map { VaultRef(profile_id: $0, handle: label + (website ?? "") + (username ?? "")) }, agents: agents)
    }

    func testLoginsByWebsiteThenNameAndCardsApart() {
        let items = [item(website: "https://www.zillow.com", username: "a"), item(website: "https://apple.com", username: "z"),
                     item(website: "https://apple.com", username: "b"), item("payment", "Business card"),
                     item("address", "Office")]
        XCTAssertEqual(VaultList.logins(items).map(VaultList.title), ["apple.com", "apple.com", "zillow.com"])
        XCTAssertEqual(VaultList.logins(items).map(\.username), ["b", "z", "a"])
        XCTAssertEqual(VaultList.others(items).map(VaultList.title), ["Business card", "Office"])
        XCTAssertEqual(VaultList.others(items).map(VaultList.detail), ["Card", "Address"])
    }

    func testSearchLooksAtWebsiteNameAndAgent() {
        let items = [item(website: "https://sos.state.tx.us", username: "owner@example.com", agents: ["default"]),
                     item(website: "https://github.com", username: "lekora", agents: ["coder"]),
                     item("payment", "Business card", agents: ["coder"])]
        let name = { ["default": "Lauren", "coder": "Atlas"][$0] ?? $0 }
        XCTAssertEqual(VaultList.logins(items, query: "state tx", agentName: name).count, 1)
        XCTAssertEqual(VaultList.logins(items, query: "owner@", agentName: name).count, 1)
        XCTAssertEqual(VaultList.logins(items, query: "atlas", agentName: name).map(VaultList.title), ["github.com"])
        XCTAssertEqual(VaultList.others(items, query: "card", agentName: name).count, 1)
        XCTAssertTrue(VaultList.logins(items, query: "golf", agentName: name).isEmpty)
    }

    /// "аpple.com" with a Cyrillic а: it must never read as apple.com, wherever it's shown or sent.
    func testALookalikeStaysInItsPlainForm() throws {
        let lookalike = "https://\u{0430}pple.com", plain = "https://xn--pple-43d.com"
        for typed in [lookalike, "\u{0430}pple.com", "xn--pple-43d.com", "XN--PPLE-43D.com", plain + "/sign-in"] {
            XCTAssertEqual(VaultList.origin(typed), plain, typed)
        }
        XCTAssertEqual(VaultList.origin("apple.com"), "https://apple.com")
        XCTAssertNil(VaultList.origin("%D0%B0pple.com"), "the same letter, written as %-codes")
        for website in [lookalike, plain, "https://%D0%B0pple.com", "\u{0430}pple"] {
            XCTAssertTrue(VaultList.address(website).allSatisfy(\.isASCII), website)
            XCTAssertTrue(VaultList.ascii(website).allSatisfy(\.isASCII), website)
        }

        for website in [lookalike, plain] {
            let saved = item(website: website, username: "me")
            XCTAssertEqual(VaultList.title(saved), "xn--pple-43d.com")
            XCTAssertEqual(VaultDraft(changing: saved).website, "xn--pple-43d.com")
            XCTAssertTrue(VaultList.logins([saved], query: "apple").isEmpty)
            XCTAssertEqual(VaultList.logins([saved], query: "\u{0430}pple.com").count, 1)
        }

        XCTAssertEqual(VaultList.sent(" \u{0430}pple.com/sign-in?next=1 "), "xn--pple-43d.com/sign-in?next=1")
        XCTAssertEqual(VaultList.sent(lookalike + ":8443"), plain + ":8443")
        XCTAssertEqual(VaultList.sent("Example.com/login?next=1"), "Example.com/login?next=1", "as typed")
        XCTAssertEqual(VaultList.otherAlphabet("\u{0430}pple.com"), "xn--pple-43d.com")
        XCTAssertNil(VaultList.otherAlphabet("apple.com"))

        var draft = VaultDraft(agents: ["default"])
        (draft.website, draft.username, draft.password) = ("\u{0430}pple.com", "me", "pw")
        XCTAssertEqual(draft.request(instanceAgents: ["default"])?.website, "xn--pple-43d.com")

        let card = PromptCard(kind: .login, id: "c_1", status: "pending", site: "\u{0430}pple.com", website: lookalike)
        XCTAssertEqual(VaultList.cardSite(card), "xn--pple-43d.com")
    }

    func testWebsitesAsTheyreKept() {
        XCTAssertEqual(VaultList.origin("sos.state.tx.us"), "https://sos.state.tx.us")
        XCTAssertEqual(VaultList.origin("https://Login.Example.com:443/a/b?c=1"), "https://login.example.com")
        XCTAssertEqual(VaultList.origin("http://router:8080/admin"), "http://router:8080")
        XCTAssertEqual(VaultList.origin("localhost"), "https://localhost")
        for wrong in ["", "example", "my site.com", "ftp://example.com", "https://me:secret@example.com"] {
            XCTAssertNil(VaultList.origin(wrong), wrong)
        }
        XCTAssertEqual(VaultList.address("https://www.example.com"), "www.example.com")
        XCTAssertEqual(VaultList.address("http://example.com"), "http://example.com", "not encrypted stays in sight")
    }

    func testALoginYouAlreadyHaveIsSaid() {
        let items = [item(website: "https://example.com", username: "me")]
        var draft = VaultDraft(agents: ["default"])
        (draft.website, draft.username) = ("example.com/sign-in", "me")
        XCTAssertNotNil(VaultList.existing(draft, in: items))
        draft.username = "someone else"
        XCTAssertNil(VaultList.existing(draft, in: items))
        XCTAssertNil(VaultList.existing(VaultDraft(changing: items[0]), in: items), "changing it is fine")
    }

    func testLongOnesWrapWithoutMadeUpHyphens() {
        XCTAssertEqual(VaultText.wrapping("me@mail.example.com"), "me@\u{200B}mail\u{200B}.example\u{200B}.com")
        XCTAssertEqual(VaultText.wrappingAnywhere("ab-c"), "a\u{200B}b\u{200B}-\u{200B}c")
    }

    func testAWebsiteBeingChangedShowsAsItsListed() {
        XCTAssertEqual(VaultDraft(changing: item(website: "https://example.com", username: "me")).website, "example.com")
        let plain = VaultDraft(changing: item(website: "http://router:8080", username: "me"))
        XCTAssertEqual(plain.website, "http://router:8080")
        XCTAssertEqual(plain.origin, "http://router:8080", "not turned into https by editing it")
        XCTAssertFalse(plain.changed)
    }

    func testWhoLosesIt() {
        let words = VaultText.removing(item(website: "https://example.com"), agents: ["Lauren", "Atlas"])
        XCTAssertTrue(words.hasPrefix("Lauren and Atlas won't be able to sign in with it"), words)
        XCTAssertEqual(VaultText.names(["A", "B", "C"]), "A, B and C")
    }
}

// MARK: - Stand-ins

@MainActor
private final class FakeAuthentication: VaultAuthenticating {
    var answer = VaultUnlock.unlocked
    /// Keeps the question up until `finish`.
    var waits = false
    private(set) var asked = 0
    private(set) var cancelled = 0
    private var waiting: CheckedContinuation<VaultUnlock, Never>?

    func unlock(reason: String) async -> VaultUnlock {
        asked += 1
        if waits { return await withCheckedContinuation { waiting = $0 } }
        return answer
    }

    func cancel() { cancelled += 1 }

    func finish(_ answer: VaultUnlock) {
        waiting?.resume(returning: answer)
        waiting = nil
    }
}

@MainActor
private final class FakePasteboard: VaultCopying {
    private(set) var copied: [String] = []
    func copy(_ text: String) { copied.append(text) }
}

@MainActor
private final class FakeCover: VaultCovering {
    private(set) var shown = false
    func show() { shown = true }
    func hide() { shown = false }
}

/// Looking up where a site's sign-in page really is (docs/vault.md).
@MainActor
final class VaultCheckTests: XCTestCase {
    private var host: FakeHost!

    private let password = "s3cret-Lone-Star!"

    override func setUp() async throws {
        host = try FakeHost()
        host.profiles = [["profile_id": "default", "name": "Lauren", "avatar": "sparkles"],
                         ["profile_id": "coder", "name": "Atlas", "avatar": "sparkles"]]
        host.history = [(1, "assistant", "Hi", "default")]
        host.hasVault = true
        host.vaultSaved = [saved("h1", "https://google.com", check: ["status": "checking"])]
        try await host.start()
    }

    override func tearDown() async throws {
        host.stop()
        host = nil
    }

    private func saved(_ handle: String, _ website: String, check: [String: String]? = nil) -> FakeHost.VaultSaved {
        .init(profile: "default", handle: handle, label: "google.com", website: website, username: "owner@example.com",
              password: password, check: check)
    }

    private func opened() async throws -> VaultModel {
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default", "coder"], activeProfileId: "default").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        await gateway.resumeSavedSession()
        _ = await waitUntil { !gateway.timeline.entries.isEmpty }
        let model = VaultModel(gateway: gateway, authenticator: FakeAuthentication(), pasteboard: FakePasteboard(),
                               cover: FakeCover(), center: NotificationCenter())
        await model.unlock()
        await model.load()
        return model
    }

    /// Hermes finished looking: the entry has new handles, and says so.
    private func moved(to website: String, check: [String: String]) async throws {
        host.vaultSaved = [saved("moved", website, check: check)]
        host.push(type: "vault.changed", data: [:])
    }

    private func sent(_ type: String) -> [[String: Any]] {
        host.received(type: type).map { $0["data"] as? [String: Any] ?? [:] }
    }

    func testAChangeReadsTheListAgainAndTheEntryIsFollowed() async throws {
        let model = try await opened()
        let old = try XCTUnwrap(model.items?.first)
        XCTAssertEqual(VaultList.signInPage(old), .checking)

        try await moved(to: "https://accounts.google.com", check: ["status": "found", "entered": "google.com"])
        let read = await waitUntil { model.items?.first?.website == "https://accounts.google.com" }
        XCTAssertTrue(read)
        let now = try XCTUnwrap(model.current(of: old))
        XCTAssertNotEqual(now.id, old.id)
        XCTAssertEqual(VaultList.signInPage(now), .found(entered: "google.com"))
    }

    func testAnEditFollowsTheMoveAndKeepsWhatWasTyped() async throws {
        let model = try await opened()
        model.draft = VaultDraft(changing: try XCTUnwrap(model.items?.first))
        model.draft?.password = "new-one-typed"
        model.draft?.agents = ["default", "coder"]

        try await moved(to: "https://accounts.google.com", check: ["status": "found", "entered": "google.com"])
        let followed = await waitUntil { model.draft?.website == "accounts.google.com" }
        XCTAssertTrue(followed, "the untouched website follows, so saving doesn't move it back")
        XCTAssertEqual(model.draft?.password, "new-one-typed")
        XCTAssertEqual(model.draft?.agents, ["default", "coder"])
        XCTAssertEqual(model.draft?.original?.refs.map(\.handle), ["moved"])
    }

    func testAnEditKeepsAWebsiteBeingTyped() async throws {
        let model = try await opened()
        model.draft = VaultDraft(changing: try XCTUnwrap(model.items?.first))
        model.draft?.website = "mail.google.com"

        try await moved(to: "https://accounts.google.com", check: ["status": "found", "entered": "google.com"])
        let followed = await waitUntil { model.draft?.original?.website == "https://accounts.google.com" }
        XCTAssertTrue(followed)
        XCTAssertEqual(model.draft?.website, "mail.google.com")
    }

    func testAskOffersTheOtherSiteAndUsingItSendsNoPassword() async throws {
        host.vaultSaved = [saved("h1", "https://google.com",
                                 check: ["status": "ask", "website": "https://signin.example.net"])]
        let model = try await opened()
        let item = try XCTUnwrap(model.items?.first)
        XCTAssertEqual(VaultList.signInPage(item), .ask("https://signin.example.net"))
        XCTAssertTrue(sent("vault.save").isEmpty, "nothing happens until you choose")

        try await model.useFoundAddress(of: item)
        let request = try XCTUnwrap(sent("vault.save").first)
        XCTAssertEqual(request["website"] as? String, "https://signin.example.net")
        XCTAssertEqual(request["username"] as? String, "owner@example.com")
        XCTAssertEqual(request["agents"] as? [String], ["default"])
        XCTAssertNil(request["password"])
        XCTAssertNil(request["label"])
        XCTAssertEqual((request["refs"] as? [[String: String]])?.first?["handle"], "h1")
        XCTAssertEqual(model.items?.map(\.website), ["https://signin.example.net"])
        XCTAssertEqual(model.current(of: item)?.website, "https://signin.example.net")
    }

    func testASuggestedLookalikeIsShownAndSentInItsPlainForm() async throws {
        host.vaultSaved = [saved("h1", "https://apple.com",
                                 check: ["status": "ask", "website": "https://\u{0430}pple.com"])]
        let model = try await opened()
        let item = try XCTUnwrap(model.items?.first)
        XCTAssertEqual(VaultList.signInPage(item), .ask("https://xn--pple-43d.com"))
        try await model.useFoundAddress(of: item)
        XCTAssertEqual(sent("vault.save").first?["website"] as? String, "https://xn--pple-43d.com")
    }

    func testKeepingMineDismissesTheQuestion() async throws {
        host.vaultSaved = [saved("h1", "https://google.com",
                                 check: ["status": "ask", "website": "https://signin.example.net"])]
        let model = try await opened()
        try await model.keepAddress(of: try XCTUnwrap(model.items?.first))
        XCTAssertEqual((sent("vault.check.dismiss").first?["refs"] as? [[String: String]])?.first?["handle"], "h1")
        XCTAssertTrue(sent("vault.save").isEmpty)
        XCTAssertNil(model.items?.first?.check)
        XCTAssertEqual(model.items?.first?.website, "https://google.com")
    }

    func testWhatEachStatusSays() throws {
        func page(_ check: String) throws -> VaultList.SignInPage? {
            let json = #"{"kind":"login","label":"","website":"https://google.com","username":"me","refs":[],"agents":[],"check":\#(check)}"#
            return VaultList.signInPage(try JSONDecoder().decode(VaultItem.self, from: Data(json.utf8)))
        }
        XCTAssertEqual(try page(#"{"status":"confirmed"}"#), .confirmed)
        XCTAssertEqual(try page(#"{"status":"not_found"}"#), .notFound)
        XCTAssertEqual(try page(#"{"status":"found","entered":"https://google.com"}"#), .found(entered: "google.com"))
        XCTAssertEqual(try page(#"{"status":"found"}"#), .found(entered: nil))
        // Nothing to choose: no other site, the same one, or not a web address.
        XCTAssertNil(try page(#"{"status":"ask"}"#))
        XCTAssertNil(try page(#"{"status":"ask","website":"https://google.com"}"#))
        XCTAssertNil(try page(#"{"status":"ask","website":"javascript:alert(1)"}"#))
        // Newer or odd: the list still loads, and says nothing.
        XCTAssertNil(try page(#"{"status":"pondering","website":"https://a.example"}"#))
        XCTAssertNil(try page(#"{"status":7}"#))
        XCTAssertNil(try page(#""soon""#))
        XCTAssertNil(try page("null"))
    }
}

/// The login card in a chat (docs/vault.md, protocol.md §31): the password goes to the host and nowhere else.
@MainActor
final class LoginCardTests: XCTestCase {
    private var host: FakeHost!
    private var directory: URL!
    private var center: NotificationCenter!

    private let password = "s3cret-Lone-Star!"

    override func setUp() async throws {
        host = try FakeHost()
        host.profiles = [["profile_id": "default", "name": "Lauren", "avatar": "sparkles"],
                         ["profile_id": "coder", "name": "Atlas", "avatar": "sparkles"]]
        host.history = [(1, "assistant", "Hi", "default")]
        try await host.start()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("login-\(UUID().uuidString)")
        center = NotificationCenter()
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

    private func loginCard(website: String = "https://www.sos.state.tx.us", expiresIn: TimeInterval = 300) -> [String: Any] {
        ["kind": "login", "id": "c_l1", "status": "pending", "site": "www.sos.state.tx.us", "website": website,
         "agent": "default", "choices": ["not_now"],
         "expires_at": ISO8601DateFormatter().string(from: Date().addingTimeInterval(expiresIn))]
    }

    /// A pending card in Lauren's chat.
    private func asked() async throws -> (GatewayClient, PromptCard) {
        let gateway = try await connected()
        host.ask(profile: "default", card: loginCard(), role: "login", text: "Needs your login for www.sos.state.tx.us")
        _ = await waitUntil { gateway.openPrompt(for: "default") != nil }
        return (gateway, try XCTUnwrap(gateway.openPrompt(for: "default")))
    }

    private func status(_ gateway: GatewayClient) -> String? { gateway.timeline.entries.compactMap(\.card).last?.status }

    private func answers() -> [[String: Any]] {
        host.received(type: "prompt.respond").compactMap { $0["data"] as? [String: Any] }
    }

    /// Everything the app has written for this instance, as one text.
    private func written() -> String {
        let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
        return files.compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined()
    }

    func testACardNeedsYou() async throws {
        let (gateway, card) = try await asked()
        XCTAssertEqual(card.kind, .login)
        XCTAssertEqual(card.site, "www.sos.state.tx.us")
        XCTAssertEqual(card.website, "https://www.sos.state.tx.us")
        XCTAssertEqual(card.agent, "default")
        XCTAssertEqual(LKPromptText.attention(for: card), "Needs a login")
        XCTAssertEqual(gateway.callPrompt(for: "default")?.id, "c_l1")
        XCTAssertTrue(gateway.isBusy("default"), "the agent is waiting")
        XCTAssertEqual(gateway.promptActions(for: card, in: "default").loginOwner, "Lauren")
        XCTAssertNil(gateway.openPrompt(for: "default", now: Date().addingTimeInterval(400)))
    }

    func testSaveSendsBothOnceAndKeepsNeither() async throws {
        let (gateway, card) = try await asked()
        let form = LoginCardForm(center: center)
        form.username = "  owner@example.com "
        form.password = password
        XCTAssertTrue(form.ready)
        await form.save(with: gateway.promptActions(for: card, in: "default").saveLogin)

        XCTAssertEqual(answers().count, 1)
        XCTAssertEqual(answers().first?["card_id"] as? String, "c_l1")
        XCTAssertEqual(answers().first?["username"] as? String, "owner@example.com")
        XCTAssertEqual(answers().first?["password"] as? String, password)
        XCTAssertEqual(host.received(type: "prompt.respond").first?["profile_id"] as? String, "default")
        XCTAssertEqual(status(gateway), "saved")
        XCTAssertNil(gateway.openPrompt(for: "default"))
        XCTAssertEqual(form.password, "")
        XCTAssertEqual(form.username, "")
        XCTAssertNil(form.failure)
        XCTAssertTrue(gateway.savingLogins.isEmpty)
        XCTAssertTrue(gateway.outbox.isEmpty)
        gateway.saveCacheNow()
        XCTAssertTrue(written().contains("Needs your login"), "the card itself is kept")
        XCTAssertFalse(written().contains(password))
        XCTAssertFalse(written().contains("owner@example.com"))
    }

    func testSavingUntilTheCardSays() async throws {
        host.loginSaveStatus = "pending"
        let (gateway, card) = try await asked()
        let ack = try await gateway.saveLogin(card, in: "default", username: "me", password: password)
        XCTAssertEqual(ack, "pending")
        XCTAssertTrue(gateway.savingLogins.contains("c_l1"))
        XCTAssertTrue(gateway.promptActions(for: card, in: "default").savingLogin)
        let seq = try XCTUnwrap(gateway.timeline.entries.last?.seq)
        host.updateCard(seq: seq, ["status": "failed"])
        let failed = await waitUntil { self.status(gateway) == "failed" }
        XCTAssertTrue(failed)
        let settled = try XCTUnwrap(gateway.timeline.entries.last?.card)
        XCTAssertEqual(LKPromptText.outcome(of: settled).text, "It couldn't be saved. Check the Vault.")
    }

    func testARefusalShowsItsReasonAndCanBeFixed() async throws {
        let (gateway, card) = try await asked()
        let form = LoginCardForm(center: center)
        form.username = "me"
        form.password = password
        await form.save { _, password in try await gateway.saveLogin(card, in: "default", username: " ", password: password) }
        XCTAssertEqual(form.failure, "Enter a username or email")
        XCTAssertEqual(form.password, password, "still there to send again")
        XCTAssertEqual(status(gateway), "pending")
        XCTAssertTrue(gateway.savingLogins.isEmpty)
    }

    func testNotNow() async throws {
        let (gateway, card) = try await asked()
        try await gateway.promptActions(for: card, in: "default").approve("not_now", nil)
        XCTAssertEqual(answers().first?["choice"] as? String, "not_now")
        XCTAssertNil(answers().first?["password"])
        XCTAssertNil(answers().first?["username"])
        XCTAssertEqual(status(gateway), "not_now")
    }

    func testNotConnectedSendsNothingThenOrLater() async throws {
        let (gateway, card) = try await asked()
        host.stop()
        _ = await waitUntil { !gateway.isOnline }
        let form = LoginCardForm(center: center)
        form.username = "me"
        form.password = password
        await form.save(with: gateway.promptActions(for: card, in: "default").saveLogin)
        XCTAssertEqual(form.failure, "Not connected to your Hermes instance. Nothing was sent.")
        XCTAssertTrue(gateway.outbox.isEmpty)
        XCTAssertTrue(answers().isEmpty)
        gateway.saveCacheNow()
        XCTAssertFalse(written().contains(password))
    }

    func testLeavingTheAppForgetsThePassword() {
        #if canImport(UIKit)
        let form = LoginCardForm(center: center)
        form.username = "me"
        form.password = password
        form.shown = true
        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        XCTAssertFalse(form.shown, "not in the app-switcher picture")
        XCTAssertEqual(form.password, password, "a glance at Control Center keeps it")
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(form.password, "")
        XCTAssertEqual(form.username, "me")
        XCTAssertFalse(form.ready)
        #endif
    }

    func testOutcomesAndLostReplies() {
        func text(_ status: String) -> String {
            LKPromptText.outcome(of: PromptCard(kind: .login, id: "x", status: status), agentName: "Lauren").text
        }
        XCTAssertEqual(text("saved"), "Saved to the Vault")
        XCTAssertEqual(text("not_now"), "You chose Not now")
        XCTAssertEqual(text("timed_out"), "Timed out — Lauren went on without it")
        XCTAssertEqual(text("closed"), "No longer needed")
        XCTAssertEqual(text("expired"), "Expired — Hermes is no longer waiting")
        XCTAssertEqual(text("something_new"), "No longer needed")
        XCTAssertEqual(LoginCardForm.problem(HostError(code: "TIMEOUT", reason: "x")),
                       "Couldn't tell whether it was saved. Check the Vault.")
        let answer = LoginAnswerData(card_id: "c", username: "me", password: password)
        var printed = ""
        dump(answer, to: &printed)
        XCTAssertFalse(printed.contains(password) || "\(answer)".contains(password))
    }

    /// A kind from a newer Lekora: the chat still loads, shows its summary, and it asks nothing of you.
    func testAnUnknownKindDoesNotBreakTheChat() async throws {
        let gateway = try await connected()
        host.ask(profile: "default", card: ["kind": "hologram", "id": "c_h", "status": "pending",
                                            "options": "not the usual shape", "choices": [["a": 1]]],
                 role: "hologram", text: "Wants to show you something")
        host.ask(profile: "default", card: loginCard(), role: "login", text: "Needs your login")
        let both = await waitUntil { gateway.timeline.entries.compactMap(\.card).count == 2 }
        XCTAssertTrue(both)
        let unknown = try XCTUnwrap(gateway.timeline.entries.first { $0.card?.id == "c_h" })
        XCTAssertEqual(unknown.card?.kind, .other("hologram"))
        XCTAssertEqual(unknown.text, "Wants to show you something")
        XCTAssertFalse(try XCTUnwrap(unknown.card).needsAttention)
        XCTAssertEqual(gateway.openPrompt(for: "default")?.kind, .login)

        gateway.saveCacheNow()
        let cache = try XCTUnwrap(ChatCacheStore(directory: directory).load(instanceId: host.instanceId))
        XCTAssertEqual(cache.entries.compactMap(\.card).map(\.kind), [.other("hologram"), .login])
    }

    /// A chat kept by an earlier version: its cards have none of the newer fields.
    func testAnOlderCachedCardStillReads() throws {
        let old = #"{"kind":"approval","id":"c1","status":"pending","command":"ls","choices":["once","deny"]}"#
        let card = try JSONDecoder().decode(PromptCard.self, from: Data(old.utf8))
        XCTAssertEqual(card.kind, .approval)
        XCTAssertNil(card.site)
        XCTAssertEqual(try JSONDecoder().decode(PromptCard.self, from: JSONEncoder().encode(card)), card)
    }
}
