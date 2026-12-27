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
        XCTAssertEqual(data["website"] as? String, "https://example.com", "only the site is kept")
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
        XCTAssertEqual(VaultText.wrappingPassword("ab-c"), "a\u{200B}b\u{200B}-\u{200B}c")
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
