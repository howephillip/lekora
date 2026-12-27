import Foundation

/// What the Vault shows and in which order, and its words: pure, so it can be tested.
enum VaultList {
    /// The website as it's kept: "https://host[:port]", from whatever was typed or pasted. nil: not one.
    /// The host is always plain ASCII ("xn--…" for another alphabet), so a lookalike can't pass for the real one.
    static func origin(_ typed: String) -> String? {
        var text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: \.isWhitespace) else { return nil }
        let hasScheme = text.contains("://")
        if !hasScheme { text = "https://" + text }
        guard let parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(),
              scheme == "https" || scheme == "http", parts.user == nil, parts.password == nil,
              // Not `host`: it turns "xn--pple-43d.com" back into something that reads as apple.com.
              let host = parts.encodedHost?.lowercased(), isPlain(host),
              hasScheme || parts.port != nil || host.contains(".") || host == "localhost"
        else { return nil }
        // The usual port goes unsaid, as Hermes keeps it.
        let port = parts.port.flatMap { $0 == (scheme == "https" ? 443 : 80) ? nil : $0 }
        return scheme + "://" + host + (port.map { ":\($0)" } ?? "")
    }

    /// Letters, digits, "-", "." and "_", or a bracketed IPv6 address. Anything else (such as "%D0%B0", which
    /// stands for a letter of another alphabet) isn't a website.
    private static func isPlain(_ host: String) -> Bool {
        if host.hasPrefix("["), host.hasSuffix("]") {
            return host.dropFirst().dropLast().allSatisfy { $0.isASCII && ($0.isHexDigit || $0 == ":" || $0 == ".") }
        }
        return !host.isEmpty && host.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-._".contains($0)) }
    }

    /// A website as it may be shown or copied: never a letter of another alphabet in it.
    static func ascii(_ website: String) -> String {
        origin(website) ?? website.addingPercentEncoding(withAllowedCharacters: printableASCII) ?? ""
    }

    private static let printableASCII = CharacterSet(charactersIn: Unicode.Scalar(UInt8(0x21))...Unicode.Scalar(UInt8(0x7E)))

    /// The website without "https://" ("http://" stays, to be seen).
    static func address(_ website: String) -> String {
        let shown = ascii(website)
        return shown.hasPrefix("https://") ? String(shown.dropFirst(8)) : shown
    }

    /// What was typed, as it's sent: untouched, so that exact page is looked at, except that letters of another
    /// alphabet go in their ASCII form.
    static func sent(_ typed: String) -> String {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.allSatisfy(\.isASCII) else { return text }
        let hasScheme = text.contains("://")
        guard let rebuilt = URLComponents(string: hasScheme ? text : "https://" + text)?.string else { return "" }
        return hasScheme ? rebuilt : String(rebuilt.dropFirst(8))
    }

    /// The ASCII form of a typed address whose site has letters of another alphabet, to be said before saving.
    static func otherAlphabet(_ typed: String) -> String? {
        guard !typed.allSatisfy(\.isASCII), let website = origin(typed), website.contains("xn--") else { return nil }
        return address(website)
    }

    /// The website on a login card: where the password would be typed.
    static func cardSite(_ card: PromptCard) -> String {
        address(card.website ?? card.site ?? "")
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
        let fields = [title(item), item.website.map(ascii), item.username, item.label, kind(item.kind)]
            + item.agents.map(agentName)
        if LKModelText.matches(query, in: fields) { return true }
        // An address typed in its own alphabet finds its ASCII form.
        guard !query.allSatisfy(\.isASCII), let website = origin(query) else { return false }
        return LKModelText.matches(address(website), in: fields)
    }

    private static func sorted(_ items: [VaultItem]) -> [VaultItem] {
        items.sorted {
            let order = title($0).localizedStandardCompare(title($1))
            if order != .orderedSame { return order == .orderedAscending }
            return ($0.username ?? "").localizedStandardCompare($1.username ?? "") == .orderedAscending
        }
    }

    /// What there is to say about a login's sign-in page.
    enum SignInPage: Equatable {
        case checking
        case found(entered: String?)
        case confirmed
        /// It's on another site: yours to decide, since the password is typed there.
        case ask(String)
        case notFound
    }

    static func signInPage(_ item: VaultItem) -> SignInPage? {
        guard item.isLogin, let check = item.check else { return nil }
        switch check.status {
        case "checking": return .checking
        case "found": return .found(entered: check.entered.flatMap { $0.isEmpty ? nil : address($0) })
        case "confirmed": return .confirmed
        case "ask":
            guard let website = check.website.flatMap(origin), website != item.website.flatMap(origin) else { return nil }
            return .ask(website)
        case "not_found": return .notFound
        default: return nil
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

    static let checking = "Checking sign-in page…"
    static let askOnRow = "Found a different sign-in address"
    static let ask = "Hermes found the sign-in page on a different address. If you use it, your password is typed there."
    static let confirmed = "Sign-in page checked."
    static let notFound = "Couldn't find the sign-in page; kept what you entered."

    static func found(entered: String?) -> String {
        entered.map { "Found the sign-in page. You entered \(wrapping($0))." } ?? "Found the sign-in page."
    }

    /// A web address or user name that wraps at its dots and @ at large text, not with a hyphen that isn't in it.
    static func wrapping(_ text: String) -> String {
        text.replacingOccurrences(of: ".", with: "\u{200B}.").replacingOccurrences(of: "@", with: "@\u{200B}")
    }

    /// Wraps between any two characters, all of it shown: for a password, where a hyphen added by the screen would
    /// read as part of it, and for the website on a login card, where the end is what says whose page it is.
    static func wrappingAnywhere(_ text: String) -> String {
        text.map(String.init).joined(separator: "\u{200B}")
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
