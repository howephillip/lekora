import XCTest
#if canImport(UIKit)
import UIKit
#endif
@testable import Lekora

/// App Lock (docs/app-lock.md): when it locks, what's in front, and that nothing opens or turns off without
/// the iPhone's own check.
@MainActor
final class AppLockTests: XCTestCase {
    /// Answers when told to, or at once with `next`.
    @MainActor
    private final class Phone: AppLockAuthenticating {
        var method = AppLockMethod.faceID
        var next: VaultUnlock? = .unlocked
        var asked: [String] = []
        var cancels = 0
        private var waiting: CheckedContinuation<VaultUnlock, Never>?

        func unlock(reason: String) async -> VaultUnlock { await answer(reason) }
        func passcode(reason: String) async -> VaultUnlock { await answer("passcode: " + reason) }
        func cancel() { cancels += 1 }

        private func answer(_ reason: String) async -> VaultUnlock {
            asked.append(reason)
            if let next { return next }
            return await withCheckedContinuation { waiting = $0 }
        }

        func reply(_ answer: VaultUnlock) {
            waiting?.resume(returning: answer)
            waiting = nil
        }
    }

    @MainActor
    private final class Screens: AppLockPresenting {
        var lockScreen = false
        var cover = false
        var keyboardPutAway = 0
        func show(lockScreen: Bool, cover: Bool) {
            self.lockScreen = lockScreen
            self.cover = cover
        }
        func dismissKeyboard() { keyboardPutAway += 1 }
    }

    private final class Unreadable: CredentialStore {
        var fails = true
        var saved: String?
        func save(key: String, value: String) throws { saved = value }
        func get(key: String) throws -> String? {
            if fails { throw KeychainError.unexpectedStatus(-25308) }
            return saved
        }
        func delete(key: String) throws { saved = nil }
    }

    private var store: InMemoryCredentialStore!
    private var phone: Phone!
    private var screens: Screens!
    private var center: NotificationCenter!
    private var clock = ContinuousClock.now

    override func setUp() async throws {
        store = InMemoryCredentialStore()
        phone = Phone()
        screens = Screens()
        center = NotificationCenter()
        clock = ContinuousClock.now
    }

    private func make(_ store: CredentialStore? = nil) -> AppLock {
        AppLock(store: store ?? self.store, authenticator: phone, screens: screens, center: center,
                now: { [unowned self] in self.clock })
    }

    /// Turned on, in front and unlocked.
    private func turnedOn(_ delay: AppLockDelay = .immediately) async -> AppLock {
        let lock = make()
        lock.becameActive()
        await lock.setOn(true)
        await lock.setDelay(delay)
        phone.asked = []
        return lock
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    /// Out to the Home Screen and back.
    private func away(_ lock: AppLock, for seconds: Int) async {
        lock.resigned()
        lock.left()
        clock = clock.advanced(by: .seconds(seconds))
        lock.comingBack()
        lock.becameActive()
        await settle()
    }

    func testItIsOffUntilYouWantIt() async {
        let lock = make()
        lock.becameActive()
        XCTAssertFalse(lock.isOn)
        XCTAssertFalse(lock.isLocked)
        lock.resigned()
        XCTAssertFalse(screens.cover)
        lock.left()
        XCTAssertFalse(screens.cover)
        XCTAssertEqual(screens.keyboardPutAway, 0)
        await away(lock, for: 3600)
        XCTAssertFalse(lock.isLocked)
        XCTAssertEqual(phone.asked, [])
    }

    func testTurningItOnAsksFirstAndIsRemembered() async {
        let lock = make()
        lock.becameActive()
        phone.next = .cancelled
        await lock.setOn(true)
        XCTAssertFalse(lock.isOn)
        XCTAssertNil(lock.problem)
        phone.next = .noPasscode
        await lock.setOn(true)
        XCTAssertFalse(lock.isOn)
        XCTAssertEqual(lock.problem, "Set a passcode on this iPhone first.")
        phone.next = .unlocked
        await lock.setOn(true)
        XCTAssertTrue(lock.isOn)
        XCTAssertFalse(lock.isLocked, "you're right there")
        XCTAssertEqual(phone.asked.last, "Turn on App Lock")
        XCTAssertTrue(make().isOn)
    }

    func testTurningItOffNeedsYou() async {
        let lock = await turnedOn()
        for refused in [VaultUnlock.cancelled, .failed, .noPasscode] {
            phone.next = refused
            await lock.setOn(false)
            XCTAssertTrue(lock.isOn, "\(refused)")
            XCTAssertTrue(make().isOn)
        }
        phone.next = .unlocked
        await lock.setOn(false)
        XCTAssertFalse(lock.isOn)
        XCTAssertEqual(phone.asked.last, "Turn off App Lock")
        XCTAssertFalse(make().isLocked)
    }

    func testLekoraStartsLockedAndAsksByItself() async {
        _ = await turnedOn(.fifteenMinutes)
        screens = Screens()
        phone.next = nil
        let lock = make()
        XCTAssertTrue(lock.isLocked, "however short a time it was gone")
        XCTAssertTrue(screens.lockScreen)
        XCTAssertEqual(phone.asked, [], "not before it's in front")
        lock.becameActive()
        await settle()
        XCTAssertEqual(phone.asked, ["Unlock Lekora"])
        phone.reply(.unlocked)
        await settle()
        XCTAssertFalse(lock.isLocked)
        XCTAssertFalse(screens.lockScreen)
        XCTAssertFalse(screens.cover)
    }

    func testAQuestionPutAwayIsntAskedAgainUntilYouComeBack() async {
        let lock = await turnedOn()
        phone.next = .cancelled
        await away(lock, for: 1)
        XCTAssertEqual(phone.asked.count, 1)
        // The question going away makes Lekora active again.
        lock.resigned()
        lock.becameActive()
        await settle()
        XCTAssertEqual(phone.asked.count, 1)
        XCTAssertTrue(lock.isLocked)
        await away(lock, for: 1)
        XCTAssertEqual(phone.asked.count, 2)
        phone.next = .unlocked
        await lock.unlock()
        XCTAssertFalse(lock.isLocked)
    }

    func testImmediately() async {
        let lock = await turnedOn()
        phone.next = nil
        lock.resigned()
        XCTAssertFalse(lock.isLocked, "the app switcher alone doesn't lock")
        XCTAssertTrue(screens.cover)
        XCTAssertFalse(screens.lockScreen)
        lock.left()
        XCTAssertTrue(lock.isLocked)
        XCTAssertTrue(screens.cover)
        XCTAssertFalse(screens.lockScreen, "the app switcher's picture is the blurred card")
        XCTAssertEqual(screens.keyboardPutAway, 1)
        lock.comingBack()
        XCTAssertTrue(screens.lockScreen, "in place before Lekora is seen")
        XCTAssertTrue(screens.cover)
        lock.becameActive()
        XCTAssertFalse(screens.cover)
        XCTAssertTrue(screens.lockScreen)
    }

    func testAfterAWhile() async {
        for (delay, seconds) in [(AppLockDelay.oneMinute, 60), (.fifteenMinutes, 900)] {
            store = InMemoryCredentialStore()
            phone.next = .unlocked
            let lock = await turnedOn(delay)
            phone.next = .cancelled
            await away(lock, for: seconds - 1)
            XCTAssertFalse(lock.isLocked, delay.title)
            XCTAssertFalse(screens.cover)
            // The time counts from each time you leave, not from the first.
            await away(lock, for: seconds - 1)
            XCTAssertFalse(lock.isLocked)
            XCTAssertEqual(phone.asked, [])
            await away(lock, for: seconds)
            XCTAssertTrue(lock.isLocked, delay.title)
            XCTAssertTrue(screens.lockScreen)
            XCTAssertEqual(phone.asked, ["Unlock Lekora"])
            phone.next = .unlocked
            await lock.unlock()
            phone.asked = []
        }
    }

    /// Face ID and passcode questions make the app inactive: they're not covered, or you couldn't see why.
    func testItsOwnQuestionIsntCovered() async {
        let lock = await turnedOn()
        phone.next = nil
        let turning = Task { await lock.setOn(false) }
        await settle()
        lock.resigned()
        XCTAssertFalse(screens.cover)
        phone.reply(.unlocked)
        await turning.value
        XCTAssertFalse(lock.isOn)
    }

    func testAnAnswerFromBeforeYouLeftIsDropped() async {
        let lock = await turnedOn()
        phone.next = nil
        await away(lock, for: 1)
        XCTAssertTrue(lock.isAsking)
        lock.left()
        XCTAssertEqual(phone.cancels, 2, "each time it's left")
        XCTAssertFalse(lock.isAsking)
        phone.reply(.unlocked)
        await settle()
        XCTAssertTrue(lock.isLocked)
    }

    func testThePasscodeButton() async {
        let lock = await turnedOn()
        phone.next = .cancelled
        await away(lock, for: 1)
        phone.next = .failed
        await lock.unlockWithPasscode()
        XCTAssertTrue(lock.isLocked)
        XCTAssertEqual(lock.problem, "That didn't work. Try again.")
        phone.next = .unlocked
        await lock.unlockWithPasscode()
        XCTAssertFalse(lock.isLocked)
        XCTAssertEqual(phone.asked.last, "passcode: Unlock Lekora")
        XCTAssertNil(lock.problem)
    }

    func testNothingChangesWhileLocked() async {
        let lock = await turnedOn()
        phone.next = .cancelled
        await away(lock, for: 1)
        phone.next = .unlocked
        await lock.setOn(false)
        await lock.setDelay(.fifteenMinutes)
        XCTAssertTrue(lock.isOn)
        XCTAssertEqual(lock.settings.delay, .immediately)
    }

    func testASettingThatCantBeReadKeepsItLocked() async {
        let keychain = Unreadable()
        phone.next = .cancelled
        let lock = make(keychain)
        XCTAssertTrue(lock.isLocked)
        XCTAssertTrue(screens.lockScreen)
        keychain.fails = false  // readable by now, and it was never turned on
        lock.becameActive()
        XCTAssertFalse(lock.isLocked)
        XCTAssertFalse(lock.isOn)
    }

    /// The Vault and Keys ask on coming back too: after the app itself, not at the same time.
    func testAnotherQuestionWaitsItsTurn() async {
        let lock = await turnedOn()
        phone.next = .cancelled
        await away(lock, for: 1)
        var went = false
        let other = Task {
            await lock.otherPromptWillAsk()
            went = true
        }
        await settle()
        XCTAssertFalse(went)
        phone.next = .unlocked
        await lock.unlock()
        await other.value
        XCTAssertTrue(went)
        lock.resigned()  // the other question
        XCTAssertFalse(screens.cover)
        lock.otherPromptAnswered()
        lock.becameActive()
        lock.resigned()
        XCTAssertTrue(screens.cover)
    }

    func testNothingNewIsReadAloudBehindIt() {
        AudioSessionOwner.appLocked = true
        defer { AudioSessionOwner.appLocked = false }
        let speaker = ReplySpeaker()
        speaker.follow(id: "reply", text: "Something private.", final: false, settings: .standard)
        XCTAssertNil(speaker.speakingId)
        let player = VoicePlayer()
        player.play(id: "note", url: URL(fileURLWithPath: "/nowhere.m4a"), from: 0)
        XCTAssertNil(player.currentId)
    }

    #if canImport(UIKit)
    /// The app's own notifications drive it, handled before UIKit takes the app switcher's picture.
    func testItFollowsTheApp() async {
        let lock = await turnedOn()
        phone.next = .cancelled
        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        XCTAssertTrue(screens.cover)
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertTrue(lock.isLocked)
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        XCTAssertTrue(screens.lockScreen)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertFalse(screens.cover)
        await settle()
        XCTAssertEqual(phone.asked, ["Unlock Lekora"])
    }
    #endif

    func testALongerWaitAsksFirst() async {
        let lock = await turnedOn()
        phone.next = .cancelled
        await lock.setDelay(.fifteenMinutes)
        XCTAssertEqual(lock.settings.delay, .immediately)
        phone.next = .failed
        await lock.setDelay(.oneMinute)
        XCTAssertEqual(lock.settings.delay, .immediately)
        XCTAssertEqual(lock.problem, "That didn't work. Try again.")
        XCTAssertEqual(phone.asked, ["Change when Lekora locks", "Change when Lekora locks"])
        phone.next = .unlocked
        await lock.setDelay(.fifteenMinutes)
        XCTAssertEqual(lock.settings.delay, .fifteenMinutes)
        phone.asked = []
        phone.next = .cancelled
        await lock.setDelay(.oneMinute)  // shorter: no question
        XCTAssertEqual(lock.settings.delay, .oneMinute)
        XCTAssertEqual(phone.asked, [])
    }

    func testWhatCanBeStoppedFromTheLockScreen() {
        final class Thing {}
        let stops = AppLockStops()
        var stopped: [String] = []
        let call = Thing(), note = Thing()
        var gone: Thing? = Thing()
        XCTAssertEqual(stops.kinds, [])
        stops.set(.sound, on: true, by: note) { stopped.append("note") }
        stops.set(.call, on: true, by: call) { stopped.append("call") }
        stops.set(.recording, on: true, by: gone!) { stopped.append("gone") }
        XCTAssertEqual(stops.kinds, [.call, .sound, .recording])
        gone = nil
        stops.refresh()
        XCTAssertEqual(stops.kinds, [.call, .sound], "what went away isn't offered")
        stops.stop(.call)
        XCTAssertEqual(stopped, ["call"])
        XCTAssertEqual(stops.soundsStopped, 0)
        stops.stop(.sound)
        XCTAssertEqual(stopped, ["call", "note"])
        XCTAssertEqual(stops.soundsStopped, 1)
        XCTAssertEqual(stops.kinds, [])
    }

    func testAReplyBeingReadCanBeStopped() {
        let speaker = ReplySpeaker()
        speaker.follow(id: "reply", text: "A long reply.", final: false, settings: .standard)
        XCTAssertTrue(AppLockStops.shared.kinds.contains(.sound))
        AppLockStops.shared.stop(.sound)
        XCTAssertNil(speaker.speakingId)
        XCTAssertFalse(AppLockStops.shared.kinds.contains(.sound))
    }

    func testThereIsOneWindowSceneOnly() {
        let manifest = Bundle.main.infoDictionary?["UIApplicationSceneManifest"] as? [String: Any]
        XCTAssertEqual(manifest?["UIApplicationSupportsMultipleScenes"] as? Bool, false)
    }

    #if canImport(UIKit)
    /// The real windows, in the test app's scene.
    func testTheWindows() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let app = try XCTUnwrap(scene.windows.first { !($0 is AppLockWindow) })
        let windows = AppLockWindows(center: center)
        let lock = make()
        windows.lock = lock
        windows.attach(scene)
        defer { windows.show(lockScreen: false, cover: false) }

        windows.show(lockScreen: false, cover: true)
        let card = try XCTUnwrap(windows.coverWindow?.rootViewController?.view.backgroundColor)
        XCTAssertEqual(card.cgColor.alpha, 1, "nothing shows through the app switcher's card")
        XCTAssertFalse(app.accessibilityElementsHidden)

        windows.show(lockScreen: true, cover: false)
        XCTAssertTrue(app.accessibilityElementsHidden, "VoiceOver and Voice Control stay out")
        XCTAssertEqual(windows.lockWindow?.accessibilityElementsHidden, false)

        // Windows of a scene that went are made again, not left in place of new ones.
        let old = try XCTUnwrap(windows.lockWindow)
        windows.discard()
        XCTAssertTrue(old.isHidden)
        XCTAssertNil(windows.lockWindow)
        windows.show(lockScreen: true, cover: false)
        let new = try XCTUnwrap(windows.lockWindow)
        XCTAssertFalse(new === old)
        XCTAssertFalse(new.isHidden)

        windows.show(lockScreen: false, cover: false)
        XCTAssertFalse(app.accessibilityElementsHidden, "as it was")
        XCTAssertNil(windows.lockWindow)
        XCTAssertNil(windows.coverWindow)
    }
    #endif

    func testSavingAgainChangesTheKeychainItemInPlace() async throws {
        let service = "com.lekora.tests.lock.\(UUID().uuidString)"
        let keychain = KeychainManager(service: service)
        defer { try? keychain.clearAll() }
        func made() -> Date? {
            var found: AnyObject?
            SecItemCopyMatching([kSecClass as String: kSecClassGenericPassword,
                                 kSecAttrService as String: service,
                                 kSecAttrAccount as String: "k",
                                 kSecReturnAttributes as String: true] as CFDictionary, &found)
            return (found as? [String: Any])?[kSecAttrCreationDate as String] as? Date
        }
        try keychain.save(key: "k", value: "first")
        let first = try XCTUnwrap(made())
        try await Task.sleep(nanoseconds: 50_000_000)
        try keychain.save(key: "k", value: "second")
        XCTAssertEqual(try keychain.get(key: "k"), "second")
        XCTAssertEqual(made(), first, "not deleted and added again")
    }

    func testItIsKeptInThisIPhonesKeychainOnly() throws {
        let keychain = KeychainManager(service: "com.lekora.tests.lock.\(UUID().uuidString)")
        defer { try? keychain.clearAll() }
        try keychain.save(key: AppLockSettings.key, value: "{\"on\":true,\"delay\":60}")
        var found: AnyObject?
        let status = SecItemCopyMatching([kSecClass as String: kSecClassGenericPassword,
                                          kSecAttrAccount as String: AppLockSettings.key,
                                          kSecReturnAttributes as String: true,
                                          kSecMatchLimit as String: kSecMatchLimitAll] as CFDictionary, &found)
        XCTAssertEqual(status, errSecSuccess)
        let items = found as? [[String: Any]] ?? []
        XCTAssertFalse(items.isEmpty)
        for item in items where (item[kSecAttrService as String] as? String)?.hasPrefix("com.lekora.tests.lock") == true {
            XCTAssertEqual(item[kSecAttrAccessible as String] as? String,
                           kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        }
        let lock = make(keychain)
        XCTAssertTrue(lock.isOn)
        XCTAssertEqual(lock.settings.delay, .oneMinute)
    }
}
