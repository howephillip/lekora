import Foundation

/// What the Vault shows and in which order, and its words: pure, so it can be tested.
enum VaultList {
    /// The website as it's kept: "https://host[:port]", from whatever was typed or pasted. nil: not one.
    static func origin(_ typed: String) -> String? {
        var text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: \.isWhitespace) else { return nil }
        let hasScheme = text.contains("://")
        if !hasScheme { text = "https://" + text }
        guard let parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(),
              scheme == "https" || scheme == "http", parts.user == nil, parts.password == nil,
              let host = parts.host?.lowercased(), !host.isEmpty,
              hasScheme || parts.port != nil || host.contains(".") || host == "localhost"
        else { return nil }
        // The usual port goes unsaid, as Hermes keeps it.
        let port = parts.port.flatMap { $0 == (scheme == "https" ? 443 : 80) ? nil : $0 }
        return scheme + "://" + host + (port.map { ":\($0)" } ?? "")
    }

    /// The website without "https://" ("http://" stays, to be seen).
    static func address(_ website: String) -> String {
        website.hasPrefix("https://") ? String(website.dropFirst(8)) : website
    }

    static func title(_ item: VaultItem) -> String {
        if item.isLogin, let website = item.website, !website.isEmpty {
            let address = address(website)
            return address.hasPrefix("www.") ? String(address.dropFirst(4)) : address
        }
        return item.label.isEmpty ? kind(item.kind) : item.label
    }

    static func kind(_ kind: String) -> String {
        switch kind {
        case "login": return "Login"
        case "payment": return "Card"
        case "address": return "Address"
        default: return "Saved Item"
        }
    }

    /// The line under the title.
    static func detail(_ item: VaultItem) -> String {
        guard item.isLogin else { return kind(item.kind) }
        return item.username.flatMap { $0.isEmpty ? nil : $0 } ?? "No user name"
    }

    static func logins(_ items: [VaultItem], query: String = "", agentName: (String) -> String = { $0 }) -> [VaultItem] {
        sorted(items.filter { $0.isLogin && matches($0, query, agentName) })
    }

    /// Cards and addresses Hermes saved: listed by name, never opened up.
    static func others(_ items: [VaultItem], query: String = "", agentName: (String) -> String = { $0 }) -> [VaultItem] {
        sorted(items.filter { !$0.isLogin && matches($0, query, agentName) })
    }

    private static func matches(_ item: VaultItem, _ query: String, _ agentName: (String) -> String) -> Bool {
        LKModelText.matches(query, in: [title(item), item.website, item.username, item.label, kind(item.kind)]
                            + item.agents.map(agentName))
    }

    private static func sorted(_ items: [VaultItem]) -> [VaultItem] {
        items.sorted {
            let order = title($0).localizedStandardCompare(title($1))
            if order != .orderedSame { return order == .orderedAscending }
            return ($0.username ?? "").localizedStandardCompare($1.username ?? "") == .orderedAscending
        }
    }

    /// The login already saved for this website and user name.
    static func existing(_ draft: VaultDraft, in items: [VaultItem]) -> VaultItem? {
        guard draft.original == nil, let origin = draft.origin else { return nil }
        let name = draft.username.trimmingCharacters(in: .whitespacesAndNewlines)
        return items.first { $0.isLogin && $0.website.flatMap(self.origin) == origin && ($0.username ?? "") == name }
    }
}

enum VaultText {
    static let neverSeen = "Your agents sign in with this, but never see the password."

    /// A web address or user name that wraps at its dots and @ at large text, not with a hyphen that isn't in it.
    static func wrapping(_ text: String) -> String {
        text.replacingOccurrences(of: ".", with: "\u{200B}.").replacingOccurrences(of: "@", with: "@\u{200B}")
    }

    /// A password on screen wraps between any two characters: a hyphen added by the screen would read as part of it.
    static func wrappingPassword(_ password: String) -> String {
        password.map(String.init).joined(separator: "\u{200B}")
    }

    static func names(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        default: return names.dropLast().joined(separator: ", ") + " and " + (names.last ?? "")
        }
    }

    static func unreadable(_ agents: [String]) -> String {
        "Couldn't read the vault of \(names(agents)), so what's only there isn't listed."
    }

    /// Show, Copy or Remove of one that isn't as it was listed. The list has been read again by then.
    static let gone = "That has changed or been removed since it was listed. Your vault has been read again."
    /// The same while saving: a save whose answer got lost may well have been done.
    static let goneSaving = "This login has changed since you opened it, so your change may already be saved. Check your vault before saving again."
    static let lostSaving = "The connection dropped, so Lekora can't tell whether it was saved. Check your vault before saving again."

    static func differs(_ first: String) -> String {
        "Your agents have different passwords saved for this. This one is \(first)'s."
    }

    static func removing(_ item: VaultItem, agents: [String]) -> String {
        let who = names(agents)
        let what = item.isLogin ? "sign in with it" : "use it"
        return "\(who.isEmpty ? "Your agents" : who) won't be able to \(what) any more. Your Hermes instance keeps a backup of the vault."
    }

    /// Plain words. The plugin's and the app's own reasons never carry anything that was typed or saved; anything
    /// else (a reply that can't be read) gets fixed words.
    static func problem(_ error: Error) -> String {
        if error is VaultModel.Locked { return "The Vault is locked." }
        if isGone(error) { return gone }
        guard let refusal = error as? HostError else { return "Your Hermes instance didn't answer as expected." }
        return refusal.reason.isEmpty ? "Hermes couldn't do that with the vault." : refusal.reason
    }

    /// The entry has changed or gone since it was listed.
    static func isGone(_ error: Error) -> Bool { (error as? HostError)?.code == "NOT_FOUND" }
}
