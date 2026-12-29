import Foundation
import LocalAuthentication
import Security
#if canImport(UIKit)
import UIKit
#endif

// App Lock (docs/app-lock.md): like a banking app, the iPhone's own Face ID or passcode in front of Lekora.
// The rules are here; the windows are in AppLockScreens.swift.

/// How long away from Lekora before it locks.
enum AppLockDelay: Int, Codable, CaseIterable, Identifiable {
    case immediately = 0
    case oneMinute = 60
    case fifteenMinutes = 900

    var id: Int { rawValue }
    var title: String {
        switch self {
        case .immediately: return "Immediately"
        case .oneMinute: return "After 1 minute"
        case .fifteenMinutes: return "After 15 minutes"
        }
    }
}

/// Kept in this iPhone's Keychain, and never copied to another one.
struct AppLockSettings: Codable, Equatable {
    var on = false
    var delay = AppLockDelay.immediately

    static let key = "appLock"
    static var keychain: CredentialStore { KeychainManager(service: "com.lekora.app.lock") }
}

/// What this iPhone checks you with.
enum AppLockMethod: Equatable {
    case faceID, touchID, opticID, passcode

    var name: String {
        switch self {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        case .passcode: return "Passcode"
        }
    }

    var symbol: String {
        switch self {
        case .faceID: return "faceid"
        case .touchID: return "touchid"
        case .opticID: return "opticid"
        case .passcode: return "lock.open"
        }
    }
}

@MainActor
protocol AppLockAuthenticating {
    var method: AppLockMethod { get }
    /// Face ID or Touch ID, with the iPhone's passcode as the fallback.
    func unlock(reason: String) async -> VaultUnlock
    /// Straight to the iPhone's passcode.
    func passcode(reason: String) async -> VaultUnlock
    func cancel()
}

/// What's in front of the app: the lock screen, and the card for the app switcher.
@MainActor
protocol AppLockPresenting: AnyObject {
    func show(lockScreen: Bool, cover: Bool)
    /// Puts the keyboard away: it has a window of its own, above ours.
    func dismissKeyboard()
}

@MainActor
final class AppLockDeviceAuthentication: AppLockAuthenticating {
    private var asking: LAContext?

    var method: AppLockMethod {
        let context = LAContext()
        var problem: NSError?
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &problem)
        // Turned down for Lekora, not set up, or locked out: only the passcode opens it.
        if let code = problem.flatMap({ LAError.Code(rawValue: $0.code) }),
           [.biometryNotAvailable, .biometryNotEnrolled, .biometryLockout].contains(code) { return .passcode }
        switch context.biometryType {
        case .faceID: return .faceID
        case .touchID: return .touchID
        case .opticID: return .opticID
        default: return .passcode
        }
    }

    func unlock(reason: String) async -> VaultUnlock {
        let context = LAContext()
        var problem: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &problem) else {
            return problem?.code == LAError.Code.passcodeNotSet.rawValue ? .noPasscode : .failed
        }
        return await ask(context) {
            try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        }
    }

    func passcode(reason: String) async -> VaultUnlock {
        var problem: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                           .devicePasscode, &problem) else {
            return await unlock(reason: reason)
        }
        let context = LAContext()
        var unavailable = false
        let answer = await ask(context) {
            do {
                return try await context.evaluateAccessControl(access, operation: .useItem, localizedReason: reason)
            } catch let error as LAError where [.userCancel, .appCancel, .systemCancel, .authenticationFailed].contains(error.code) {
                throw error
            } catch {
                unavailable = true  // e.g. a simulator, which has no passcode screen of its own
                return false
            }
        }
        // It couldn't be asked this way: the usual question, which has the passcode too.
        return unavailable ? await unlock(reason: reason) : answer
    }

    private func ask(_ context: LAContext, _ question: () async throws -> Bool) async -> VaultUnlock {
        asking = context
        defer { if asking === context { asking = nil } }
        do {
            return try await question() ? .unlocked : .failed
        } catch let error as LAError where [.userCancel, .appCancel, .systemCancel].contains(error.code) {
            return .cancelled
        } catch {
            return .failed
        }
    }

    func cancel() {
        asking?.invalidate()
        asking = nil
    }
}

/// Whether Lekora is locked, and when it locks. One for the app (`shared`).
@MainActor
final class AppLock: ObservableObject {
    static let shared: AppLock = {
        #if canImport(UIKit)
        let screens = AppLockWindows()
        AppLockHost.windows = screens
        let lock = AppLock(screens: screens) { AudioSessionOwner.appLocked = $0 }
        screens.lock = lock
        return lock
        #else
        return AppLock()
        #endif
    }()

    @Published private(set) var settings: AppLockSettings
    @Published private(set) var isLocked: Bool {
        didSet {
            guard isLocked != oldValue else { return }
            lockChanged(isLocked)
            if !isLocked {
                let waiting = waiters
                waiters = []
                waiting.forEach { $0.resume() }
            }
        }
    }
    /// A Face ID or passcode question of App Lock's is up.
    @Published private(set) var isAsking = false
    @Published private(set) var problem: String?

    private let store: CredentialStore
    private let authenticator: AppLockAuthenticating
    private let screens: AppLockPresenting?
    private let now: () -> ContinuousClock.Instant
    private let lockChanged: (Bool) -> Void
    private var observers: [NSObjectProtocol] = []
    private let center: NotificationCenter

    /// The setting couldn't be read (the Keychain, early after a restart): locked until it can.
    private var unreadable = false
    /// In the background.
    private var away = false
    private var covered = false
    private var leftAt: ContinuousClock.Instant?
    /// The lock screen asks by itself once each time you come to it.
    private var asksWhenActive = false
    private var active = false
    /// Counts the times Lekora was locked or left: an answer from before is dropped.
    private var rounds = 0
    /// The Vault's or Keys' question is up.
    private var otherPrompts = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var isOn: Bool { settings.on }
    var method: AppLockMethod { authenticator.method }

    init(store: CredentialStore = AppLockSettings.keychain, authenticator: AppLockAuthenticating? = nil,
         screens: AppLockPresenting? = nil, center: NotificationCenter = .default,
         now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now },
         lockChanged: @escaping (Bool) -> Void = { _ in }) {
        self.store = store
        self.authenticator = authenticator ?? AppLockDeviceAuthentication()
        self.screens = screens
        self.center = center
        self.now = now
        self.lockChanged = lockChanged
        let read = Self.read(store)
        settings = read ?? AppLockSettings(on: true)
        unreadable = read == nil
        isLocked = read?.on ?? true
        asksWhenActive = isLocked
        lockChanged(isLocked)
        refresh()
        #if canImport(UIKit)
        // UIKit posts these on the main thread, and they're handled before it goes on: the app switcher's
        // picture is taken right after.
        func on(_ name: Notification.Name, _ work: @escaping @MainActor (AppLock) -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { if let self { work(self) } }
            })
        }
        on(UIApplication.willResignActiveNotification) { $0.resigned() }
        on(UIApplication.didEnterBackgroundNotification) { $0.left() }
        on(UIApplication.willEnterForegroundNotification) { $0.comingBack() }
        on(UIApplication.didBecomeActiveNotification) { $0.becameActive() }
        #endif
    }

    deinit {
        observers.forEach(center.removeObserver)
    }

    /// nil when it can't be read, which is not the same as never set.
    private static func read(_ store: CredentialStore) -> AppLockSettings? {
        do {
            guard let text = try store.get(key: AppLockSettings.key) else { return AppLockSettings() }
            return (try? JSONDecoder().decode(AppLockSettings.self, from: Data(text.utf8))) ?? AppLockSettings(on: true)
        } catch {
            return nil
        }
    }

    private func save(_ new: AppLockSettings) -> Bool {
        do {
            let data = try JSONEncoder().encode(new)
            try store.save(key: AppLockSettings.key, value: String(decoding: data, as: UTF8.self))
            settings = new
            return true
        } catch {
            problem = "That couldn't be saved. Try again."
            return false
        }
    }

    // MARK: - Settings

    /// Turning it on or off both ask first: on, so it's known to open; off, so only you can.
    func setOn(_ on: Bool) async {
        guard on != settings.on, !isLocked, !isAsking else { return }
        guard await approved(on ? "Turn on App Lock" : "Turn off App Lock") else { return }
        var new = settings
        new.on = on
        _ = save(new)
        leftAt = nil
    }

    /// A longer wait asks first: it leaves Lekora open to whoever picks the phone up. A shorter one doesn't.
    func setDelay(_ delay: AppLockDelay) async {
        guard !isLocked, !isAsking, delay != settings.delay else { return }
        if delay.rawValue > settings.delay.rawValue {
            guard await approved("Change when Lekora locks") else { return }
        }
        var new = settings
        new.delay = delay
        _ = save(new)
    }

    /// Whether you said yes to a change; what went wrong is shown on the page.
    private func approved(_ reason: String) async -> Bool {
        switch await ask({ await self.authenticator.unlock(reason: reason) }) {
        case .unlocked: return true
        case .cancelled, nil: break
        case .failed: problem = "That didn't work. Try again."
        case .noPasscode: problem = "Set a passcode on this iPhone first."
        }
        return false
    }

    /// The page was closed: what went wrong there isn't news any more.
    func forgetProblem() { problem = nil }

    // MARK: - Unlocking

    func unlock() async {
        await open { await self.authenticator.unlock(reason: "Unlock Lekora") }
    }

    func unlockWithPasscode() async {
        await open { await self.authenticator.passcode(reason: "Unlock Lekora") }
    }

    private func open(_ question: @escaping () async -> VaultUnlock) async {
        guard isLocked, !isAsking else { return }
        asksWhenActive = false
        switch await ask(question) {
        case .unlocked:
            isLocked = false
            refresh()
        case .cancelled, nil: break
        case .failed: problem = "That didn't work. Try again."
        case .noPasscode: problem = "Set a passcode on this iPhone to open Lekora."
        }
    }

    /// nil when Lekora was left meanwhile: the answer is too late.
    private func ask(_ question: () async -> VaultUnlock) async -> VaultUnlock? {
        problem = nil
        isAsking = true
        let round = rounds
        let answer = await question()
        guard round == rounds else { return nil }
        isAsking = false
        return answer
    }

    /// Another question of Lekora's (the Vault's, Keys') waits until the app itself is open: two at once
    /// would cancel each other.
    func otherPromptWillAsk() async {
        while isLocked {
            await withCheckedContinuation { waiters.append($0) }
        }
        otherPrompts += 1
    }

    func otherPromptAnswered() {
        otherPrompts = max(0, otherPrompts - 1)
    }

    // MARK: - Leaving and coming back

    /// Not in front any more, maybe on the way to the app switcher. A Face ID question does this too, and
    /// isn't covered.
    func resigned() {
        active = false
        if settings.on, !isAsking, otherPrompts == 0 { covered = true }
        refresh()
    }

    func left() {
        away = true
        active = false
        guard settings.on else { return }
        rounds += 1
        authenticator.cancel()
        isAsking = false
        problem = nil
        covered = true
        if !isLocked {
            if settings.delay == .immediately {
                isLocked = true
            } else if leftAt == nil {
                leftAt = now()
            }
        }
        screens?.dismissKeyboard()
        refresh()
    }

    func comingBack() {
        away = false
        lockIfAwayTooLong()
        asksWhenActive = isLocked
        refresh()
    }

    func becameActive() {
        away = false
        active = true
        if unreadable, let read = Self.read(store) {
            unreadable = false
            settings = read
            if !read.on { isLocked = false }
        }
        lockIfAwayTooLong()
        covered = false
        refresh()
        askIfDue()
    }

    /// The lock screen came up: it asks by itself, once.
    func askIfDue() {
        guard active, isLocked, asksWhenActive, !isAsking else { return }
        asksWhenActive = false
        Task { await unlock() }
    }

    private func lockIfAwayTooLong() {
        defer { leftAt = nil }
        guard settings.on, !isLocked, let leftAt else { return }
        if leftAt.duration(to: now()) >= .seconds(settings.delay.rawValue) { isLocked = true }
    }

    /// In the background the lock screen waits behind the app switcher's card, which is what the app switcher
    /// shows. It's put in place before Lekora is seen again.
    func refresh() {
        screens?.show(lockScreen: isLocked && !away, cover: covered && settings.on)
    }
}
