import Combine
import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// A key about to be typed: which one, and for whom. The value is never here: it lives only in the field on
/// screen, and goes when the field does.
struct KeyDraft: Equatable, CustomStringConvertible, CustomReflectable {
    /// The key being added or replaced; nil for one of your own.
    var key: HermesKey?
    /// What you're calling a key of your own, exactly as typed.
    var name = ""
    var agents: Set<String> = []

    /// A key pasted into the name box by mistake isn't printed either.
    var description: String { "KeyDraft(hidden)" }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// What a change had to say about when it takes effect, and where it didn't work. Names only.
struct KeyReport: Equatable {
    var label: String
    /// Agents for which Hermes must be restarted.
    var restart: [String] = []
    var failed: [HermesKeyFailure] = []
    /// "Start a new chat…"
    var notes: [String] = []
}

/// How asking about a name of your own went.
enum KeyNameCheck: Equatable {
    case asking
    case answered(HermesKeyCheck)
    /// The computer won't have it as a name (it looks like a key): its reason, and nothing is saved under it.
    case refused(String)
    /// It didn't work: the key is saved under your name, and nothing is said.
    case noAnswer
}

/// What the Keys screen holds while it's open (docs/keys.md), locked like the Vault. Nothing of it is written
/// down: locking, or leaving the page, throws it away.
@MainActor
final class KeysModel: ObservableObject {
    let gateway: GatewayClient

    @Published private(set) var isUnlocked = false
    @Published private(set) var isAsking = false
    /// Why it didn't open.
    @Published private(set) var lockProblem: String?
    /// nil: not asked for yet (or locked).
    @Published private(set) var keys: [HermesKey]?
    @Published private(set) var unreadable: [String] = []
    @Published private(set) var failure: String?
    @Published var draft: KeyDraft? {
        didSet { if draft == nil { forgetNames() } }
    }
    /// Names of your own that were asked about, each by the name asked: an answer counts for that name only.
    @Published private(set) var nameChecks: [String: KeyNameCheck] = [:]
    /// By key name. No values in it, so it outlasts the lock.
    @Published private(set) var reports: [String: KeyReport] = [:]

    /// Keys was locked while you waited for this.
    struct Locked: Error {}

    private let authenticator: VaultAuthenticating
    private let cover: VaultCovering
    /// Counts the locks: an answer from before the last one is dropped.
    private var locks = 0
    /// Counts the readings of the list: only the newest one's answer is used.
    private var loads = 0
    private var nameTasks: [String: Task<Void, Never>] = [:]
    private var asked = false
    /// Leaving Lekora locked an open page: ask again on the way back.
    private var askWhenBack = false
    private var watching: Set<AnyCancellable> = []

    init(gateway: GatewayClient, authenticator: VaultAuthenticating? = nil, cover: VaultCovering? = nil,
         center: NotificationCenter = .default) {
        self.gateway = gateway
        self.authenticator = authenticator ?? VaultAuthentication.standard()
        self.cover = cover ?? VaultWindowCover()
        // Another phone changed a key (`keys.changed`): read the list again, if it's open.
        gateway.$keysChanges.dropFirst().sink { [weak self] _ in
            Task { @MainActor [weak self] in await self?.load() }
        }.store(in: &watching)
        // Hermes restarted: nothing waits for a restart any more.
        gateway.$hermesBoot.compactMap { $0 }.removeDuplicates().dropFirst().sink { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.reports = self.reports.mapValues { var report = $0; report.restart = []; return report }
            }
        }.store(in: &watching)
        #if canImport(UIKit)
        // UIKit posts these on the main thread, and they're handled before it goes on.
        func on(_ name: Notification.Name, _ work: @escaping @MainActor (KeysModel) -> Void) {
            center.publisher(for: name).sink { [weak self] _ in
                MainActor.assumeIsolated { if let self { work(self) } }
            }.store(in: &watching)
        }
        on(UIApplication.willResignActiveNotification) { if $0.isUnlocked { $0.cover.show() } }
        on(UIApplication.didEnterBackgroundNotification) { model in
            let wasOpen = model.isUnlocked || model.isAsking
            model.lock()
            model.askWhenBack = wasOpen
        }
        on(UIApplication.didBecomeActiveNotification) { model in
            model.cover.hide()
            if model.askWhenBack {
                model.askWhenBack = false
                Task { await model.unlock() }
            }
        }
        #endif
    }

    // MARK: - The lock

    /// When the page opens: asks by itself, once.
    func askFirstTime() async {
        if !asked { await unlock() }
    }

    func unlock() async {
        guard !isUnlocked, !isAsking else { return }
        asked = true
        isAsking = true
        lockProblem = nil
        let round = locks
        let answer = await authenticator.unlock(reason: "Unlock your Keys")
        guard round == locks else { return }  // locked meanwhile: this answer is too late
        isAsking = false
        switch answer {
        case .unlocked: isUnlocked = true
        case .cancelled: break
        case .failed: lockProblem = "That didn't work. Try again."
        case .noPasscode: lockProblem = "Set a passcode on this iPhone first. Keys stays locked without one."
        }
    }

    func lock() {
        locks += 1
        authenticator.cancel()
        isUnlocked = false
        isAsking = false
        lockProblem = nil
        keys = nil
        unreadable = []
        failure = nil
        forgetNames()
    }

    // MARK: - Whose

    /// Every agent on the instance, in its order: a key is for all of them.
    var agents: [String] { gateway.profiles.map(\.profile_id) }

    // MARK: - The list

    /// Returns what went wrong, if something did.
    @discardableResult
    func load() async -> String? {
        guard isUnlocked, gateway.isOnline else { return nil }
        let round = locks
        loads += 1
        let mine = loads
        do {
            let got = try await gateway.listKeys()
            guard round == locks, mine == loads else { return nil }
            keys = got.keys
            unreadable = got.unreadable ?? []
            failure = nil
            return nil
        } catch {
            guard round == locks, mine == loads else { return nil }
            let words = KeysText.problem(error)
            if keys == nil { failure = words }
            return words
        }
    }

    func key(_ name: String) -> HermesKey? { keys?.first { $0.name == name } }

    // MARK: - A name of your own

    /// Asks the computer about `label`, once; returns when that's answered. Offline, nothing is asked.
    func checkName(_ label: String) async {
        if let running = nameTasks[label] { return await running.value }
        guard isUnlocked, gateway.isOnline, nameChecks[label] == nil, KeysText.labelFits(label) else { return }
        let round = locks
        nameChecks[label] = .asking
        let task = Task { [weak self, gateway] in
            var result: KeyNameCheck?
            do {
                result = .answered(try await gateway.checkKeyName(label))
            } catch {
                switch error as? HostError {
                case let refusal? where refusal.code == "INVALID_REQUEST": result = .refused(refusal.reason)
                // A dropped connection says nothing about the name: asked again next time.
                case let lost? where lost.code == "DISCONNECTED": break
                default: result = .noAnswer
                }
            }
            guard let self, round == self.locks else { return }
            self.nameChecks[label] = result
            self.nameTasks[label] = nil
        }
        nameTasks[label] = task
        await task.value
    }

    /// What the computer made of this name, once it has said.
    func checked(_ label: String) -> HermesKeyCheck? {
        if case .answered(let answer) = nameChecks[label] { return answer }
        return nil
    }

    private func forgetNames() {
        nameTasks = [:]
        if !nameChecks.isEmpty { nameChecks = [:] }
    }

    // MARK: - Changing it

    @discardableResult
    func save(_ name: String, value: String, for agents: [String], label: String? = nil,
              group: String? = nil) async throws -> HermesKeyChange {
        guard isUnlocked else { throw Locked() }
        let before = key(name)
        let round = locks
        let change = try await gateway.setKey(name, value: value, for: agents, label: label, group: group)
        note(change, saved: true, before: before)
        if round == locks { apply(change.key) }
        return change
    }

    /// Gives agents without it the key the others have.
    @discardableResult
    func share(_ name: String, with agents: [String]) async throws -> HermesKeyChange {
        guard isUnlocked else { throw Locked() }
        let before = key(name)
        let round = locks
        let change = try await gateway.shareKey(name, with: agents)
        note(change, saved: true, before: before)
        if round == locks { apply(change.key) }
        return change
    }

    @discardableResult
    func remove(_ name: String, from agents: [String]) async throws -> HermesKeyChange {
        guard isUnlocked else { throw Locked() }
        let before = key(name)
        let round = locks
        let change = try await gateway.removeKey(name, from: agents)
        note(change, saved: false, before: before)
        if round == locks { apply(change.key) }
        return change
    }

    private func apply(_ key: HermesKey) {
        guard var list = keys else { return }
        loads += 1  // a list asked for before this change is out of date
        // A key of your own that no agent has any more is gone.
        if key.isOwn, !key.agents.contains(where: \.isSet) {
            list.removeAll { $0.name == key.name }
        } else if let index = list.firstIndex(where: { $0.name == key.name }) {
            list[index] = key
        } else {
            list.append(key)
        }
        keys = list
    }

    private func note(_ change: HermesKeyChange, saved: Bool, before: HermesKey?) {
        var report = KeyReport(label: change.key.label)
        // Still waiting for a restart from an earlier change.
        let earlier = reports[change.key.name]?.restart ?? []
        report.restart = earlier + (change.restart ?? []).filter { !earlier.contains($0) }
        if change.restart?.isEmpty == false { gateway.restartWanted = true }
        report.failed = change.failed ?? []
        report.notes = KeysText.newChatNotes(group: change.key.group, saved: saved, before: before,
                                             done: (saved ? change.changed : change.removed) ?? [])
        reports[change.key.name] = report
    }
}
