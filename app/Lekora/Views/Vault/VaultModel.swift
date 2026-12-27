import Combine
import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// A login being typed, new or changed. Only in memory, so that leaving Lekora to copy something doesn't
/// lose it: it's behind the lock until you're back.
struct VaultDraft: Equatable, CustomStringConvertible, CustomReflectable {
    /// The entry being changed; nil for a new one.
    var original: VaultItem?
    var website = ""
    var username = ""
    /// Empty when changing one: the saved password is kept.
    var password = ""
    var agents: Set<String> = []

    var description: String { "VaultDraft(hidden)" }
    var customMirror: Mirror { Mirror(self, children: [:]) }

    init(agents: Set<String>) {
        self.agents = agents
    }

    init(changing item: VaultItem) {
        original = item
        website = item.website.map(VaultList.address) ?? ""
        username = item.username ?? ""
        agents = Set(item.agents)
    }

    /// The entry changed while it was being edited (Hermes found its sign-in page, or another phone): what
    /// hasn't been typed over follows it.
    mutating func follow(_ now: VaultItem) {
        guard let original else { return }
        let was = VaultDraft(changing: original), next = VaultDraft(changing: now)
        if website == was.website { website = next.website }
        if username == was.username { username = next.username }
        if agents == was.agents { agents = next.agents }
        self.original = now
    }

    /// The website as it's kept; nil when it isn't one.
    var origin: String? { VaultList.origin(website) }

    var ready: Bool {
        origin != nil && !agents.isEmpty && !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (original != nil || !password.isEmpty)
    }

    /// Anything typed that would be lost.
    var changed: Bool {
        guard let original else { return !(website.isEmpty && username.isEmpty && password.isEmpty) }
        let was = VaultDraft(changing: original)
        return website != was.website || username != was.username || !password.isEmpty || agents != was.agents
    }

    /// `instanceAgents`: the order to send the chosen ones in. No label: Hermes keeps the one it has.
    func request(instanceAgents: [String]) -> VaultSaveRequest? {
        guard ready else { return nil }
        let chosen = instanceAgents.filter(agents.contains) + agents.subtracting(instanceAgents).sorted()
        // As typed: an exact sign-in page is where Hermes looks first. It keeps only the site.
        return VaultSaveRequest(refs: original?.refs, website: VaultList.sent(website),
                                username: username.trimmingCharacters(in: .whitespacesAndNewlines),
                                password: password.isEmpty ? nil : password, agents: chosen)
    }
}

/// What the Vault screen holds while it's open (docs/vault.md). Nothing of it is written down: locking, or
/// leaving the page, throws it away.
@MainActor
final class VaultModel: ObservableObject {
    let gateway: GatewayClient

    @Published private(set) var isUnlocked = false
    @Published private(set) var isAsking = false
    /// Why it didn't open.
    @Published private(set) var lockProblem: String?
    /// nil: not asked for yet (or locked).
    @Published private(set) var items: [VaultItem]?
    @Published private(set) var unreadable: [String] = []
    @Published private(set) var failure: String?
    /// The passwords on show, by entry.
    @Published private(set) var revealed: [String: VaultSecret] = [:]
    @Published var draft: VaultDraft?
    /// The last change saved, for the page that shows that entry.
    @Published private(set) var saved: Saved?

    struct Saved: Equatable {
        let replaced: String?
        let item: VaultItem
    }

    /// The Vault was locked while you waited for this.
    struct Locked: Error {}

    private let authenticator: VaultAuthenticating
    private let pasteboard: VaultCopying
    private let cover: VaultCovering
    /// Counts the locks: an answer from before the last one is dropped.
    private var locks = 0
    /// Counts the readings of the list: only the newest one's answer is used.
    private var loads = 0
    private var asked = false
    /// Leaving Lekora locked an open Vault: ask again on the way back.
    private var askWhenBack = false
    private var watching: Set<AnyCancellable> = []

    init(gateway: GatewayClient, authenticator: VaultAuthenticating? = nil, pasteboard: VaultCopying? = nil,
         cover: VaultCovering? = nil, center: NotificationCenter = .default) {
        self.gateway = gateway
        self.authenticator = authenticator ?? VaultAuthentication.standard()
        self.pasteboard = pasteboard ?? VaultPasteboard()
        self.cover = cover ?? VaultWindowCover()
        // Hermes changed something (`vault.changed`): read it again, if it's open.
        gateway.$vaultChanges.dropFirst().sink { [weak self] _ in
            Task { @MainActor [weak self] in await self?.load() }
        }.store(in: &watching)
        #if canImport(UIKit)
        // UIKit posts these on the main thread, and they're handled before it goes on.
        func on(_ name: Notification.Name, _ work: @escaping @MainActor (VaultModel) -> Void) {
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
        let answer = await authenticator.unlock(reason: "Unlock your Vault")
        guard round == locks else { return }  // locked meanwhile: this answer is too late
        isAsking = false
        switch answer {
        case .unlocked: isUnlocked = true
        case .cancelled: break
        case .failed: lockProblem = "That didn't work. Try again."
        case .noPasscode: lockProblem = "Set a passcode on this iPhone first. The Vault stays locked without one."
        }
    }

    func lock() {
        locks += 1
        authenticator.cancel()
        isUnlocked = false
        isAsking = false
        lockProblem = nil
        items = nil
        unreadable = []
        failure = nil
        revealed = [:]
        saved = nil
    }

    // MARK: - The list

    /// Returns what went wrong, if something did.
    @discardableResult
    func load() async -> String? {
        guard isUnlocked, gateway.isOnline else { return nil }
        let round = locks
        loads += 1
        let mine = loads
        do {
            let got = try await gateway.vaultList()
            guard round == locks, mine == loads else { return nil }
            items = got.items
            unreadable = got.unreadable
            failure = nil
            revealed = revealed.filter { id, _ in got.items.contains { $0.id == id } }
            if let original = draft?.original, let now = current(of: original), now != original { draft?.follow(now) }
            return nil
        } catch {
            guard round == locks, mine == loads else { return nil }
            let words = VaultText.problem(error)
            if items == nil { failure = words }
            return words
        }
    }

    /// The entry as it is now: the same one; else, for a login with the same user name, one that shares a
    /// copy, has the same website, or is where Hermes moved it (its handles change then).
    func current(of item: VaultItem) -> VaultItem? {
        if let same = items?.first(where: { $0.id == item.id }) { return same }
        guard item.isLogin else { return nil }
        let logins = items?.filter { $0.isLogin && $0.username == item.username } ?? []
        let suggested = item.check?.website.flatMap(VaultList.origin), mine = item.website.flatMap(VaultList.origin)
        return logins.first { !Set($0.refs).isDisjoint(with: item.refs) }
            ?? logins.first { $0.website == item.website }
            ?? logins.first {
                suggested != nil && $0.website.flatMap(VaultList.origin) == suggested
                    || mine != nil && $0.check?.entered.flatMap(VaultList.origin) == mine
            }
    }

    // MARK: - A password

    /// Asks for it, and only hands it on if the Vault wasn't locked meanwhile.
    private func secret(of item: VaultItem) async throws -> VaultSecret {
        guard isUnlocked else { throw Locked() }
        let round = locks
        let secret = try await gateway.vaultReveal(item.refs)
        guard round == locks else { throw Locked() }
        return secret
    }

    func show(_ item: VaultItem) async throws {
        revealed[item.id] = try await secret(of: item)
    }

    func hide(_ item: VaultItem) {
        revealed[item.id] = nil
    }

    /// Copies the one on show, else asks for it. Returns it, to say when agents hold different ones.
    @discardableResult
    func copyPassword(of item: VaultItem) async throws -> VaultSecret {
        let secret: VaultSecret
        if let shown = revealed[item.id] { secret = shown } else { secret = try await self.secret(of: item) }
        pasteboard.copy(secret.password)
        return secret
    }

    func copy(_ text: String) {
        guard isUnlocked else { return }
        pasteboard.copy(text)
    }

    // MARK: - Changing it

    /// The list is read again afterwards: a save can join another entry with the same website and user name.
    @discardableResult
    func save(_ request: VaultSaveRequest, replacing old: VaultItem?) async throws -> VaultItem {
        guard isUnlocked else { throw Locked() }
        let round = locks
        let item = try await gateway.vaultSave(request)
        guard round == locks else { return item }
        if let old { revealed[old.id] = nil }
        revealed[item.id] = nil
        // At once, for when reading again doesn't work.
        items = (items ?? []).filter {
            $0.id != old?.id && !($0.isLogin && $0.website == item.website && $0.username == item.username)
        } + [item]
        saved = Saved(replaced: old?.id, item: item)
        await load()
        return item
    }

    /// Hermes found the sign-in page on another site, and you chose it. No password is sent: each agent
    /// keeps its own.
    func useFoundAddress(of item: VaultItem) async throws {
        guard let website = item.check?.website.flatMap(VaultList.origin) else { return }
        try await save(VaultSaveRequest(refs: item.refs, website: website, username: item.username ?? "",
                                        password: nil, agents: item.agents), replacing: item)
    }

    /// You chose to keep the website as you entered it.
    func keepAddress(of item: VaultItem) async throws {
        guard isUnlocked else { throw Locked() }
        let round = locks
        try await gateway.vaultDismissCheck(item.refs)
        guard round == locks else { return }
        if let index = items?.firstIndex(where: { $0.id == item.id }) { items?[index].check = nil }
        await load()
    }

    func remove(_ item: VaultItem) async throws {
        guard isUnlocked else { throw Locked() }
        let round = locks
        try await gateway.vaultRemove(item.refs)
        guard round == locks else { return }
        revealed[item.id] = nil
        items?.removeAll { $0.id == item.id }
    }
}
