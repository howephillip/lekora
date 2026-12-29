import CryptoKit
import Foundation

/// Where a key of your own goes, from what you called it and what the computer made of that. The computer's tidy
/// title and name are used unless you choose what you typed.
struct KeyNaming: Equatable {
    /// The name as typed, without the spaces around it.
    var label: String
    var answer: HermesKeyCheck? = nil
    var useTyped = false
    /// The category you chose over the computer's.
    var picked: String? = nil

    private var taken: HermesKeyCheck? { useTyped ? nil : answer }

    /// The key it's saved as: what agents know it as.
    var name: String {
        guard !label.isEmpty else { return "" }
        guard let taken else { return KeysText.derivedName(label) }
        return taken.match?.name ?? taken.name
    }

    /// What your lists call it.
    var title: String {
        guard let title = taken?.title, !title.isEmpty else { return label }
        return title
    }

    /// Where it's listed: your choice, else the computer's suggestion, whichever name is used. nil: nothing to
    /// choose (a service Hermes keeps a key for, or a plugin from before categories).
    var category: String? {
        guard !label.isEmpty, taken?.match == nil, let suggested = answer?.group else { return nil }
        if let picked { return picked }
        return KeysList.categories.contains { $0.id == suggested } ? suggested : "own"
    }

    /// There's something else to choose: the computer's answer differs from what you typed.
    var offersTyped: Bool {
        guard let answer else { return false }
        return (answer.match?.name ?? answer.name) != KeysText.derivedName(label)
            || (!answer.title.isEmpty && answer.title != label)
    }

    /// A further key beside one already saved under `name`: the first of 2, 3… that nobody has. The number goes
    /// before the ending ("HOSTINGER_2_API_KEY"), as the computer only writes names that end like a key.
    static func another(_ name: String, _ title: String, taken: (String) -> Bool) -> (name: String, title: String) {
        let ending = KeysText.endings.first(where: name.hasSuffix)
        let stem = ending.map { String(name.dropLast($0.count)) } ?? name
        let end = ending ?? "_API_KEY"
        var number = 2
        while true {
            let next = KeysText.cut(stem, to: KeysText.nameLimit - end.count - "_\(number)".count) + "_\(number)" + end
            if number >= 99 || !taken(next) {
                let after = " \(number)"
                let room = max(0, KeysText.labelLimit - after.count)
                return (next, String(String.UnicodeScalarView(title.unicodeScalars.prefix(room))) + after)
            }
            number += 1
        }
    }
}

/// What the Keys screens show and in which order, and their words: pure, so it can be tested.
enum KeysList {
    static let groups = [("models", "Models"), ("voice", "Voice and Calls"), ("tools", "Tools"),
                         ("skills", "Skills"), ("chat_apps", "Chat Apps"), ("own", "Your Own")]

    /// What a key of your own can be listed under, by the list's own titles.
    static let categories: [(id: String, title: String)] = groups
        .filter { ["models", "voice", "tools", "own"].contains($0.0) }
        .map { (id: $0.0, title: $0.1) }

    static func categoryTitle(_ id: String) -> String { groups.first { $0.0 == id }?.1 ?? "Your Own" }

    /// Who "Give to All Agents" would give it to: those without it. Nobody when no agent has it in its own key file
    /// to copy from, they hold different keys, or it's a chat app's (one bot, one agent) or a skill's (added one
    /// agent at a time).
    static func shareable(_ key: HermesKey, among agents: [String]) -> [String] {
        guard categories.contains(where: { $0.id == key.group }), key.one_agent != true, key.same != false,
              holders(key, among: agents).contains(where: { entry(key, $0)?.from == nil }) else { return [] }
        return agents.filter { entry(key, $0)?.isSet != true }
    }

    struct Group: Identifiable, Equatable {
        let id: String
        let title: String
        let keys: [HermesKey]
    }

    /// The groups with something in them; in each, the keys someone has come first.
    static func grouped(_ keys: [HermesKey], query: String, agents: [String]) -> [Group] {
        let known = Set(groups.map(\.0))
        return groups.compactMap { id, title in
            let mine = keys.filter { key in
                (known.contains(key.group) ? key.group : "own") == id
                    && LKModelText.matches(query, in: [key.label, key.name, title])
            }
            .sorted {
                let a = !holders($0, among: agents).isEmpty, b = !holders($1, among: agents).isEmpty
                if a != b { return a }
                return $0.label.localizedStandardCompare($1.label) == .orderedAscending
            }
            return mine.isEmpty ? nil : Group(id: id, title: title, keys: mine)
        }
    }

    /// Who is ticked when a key is about to be typed: every agent. A chat app token goes to one (one bot, one
    /// agent): the one that has it, else you pick.
    static func ticked(_ key: HermesKey?, agents: [String]) -> Set<String> {
        guard let key, key.one_agent == true, agents.count > 1 else { return Set(agents) }
        let have = holders(key, among: agents)
        return have.count == 1 ? Set(have) : []
    }

    static func entry(_ key: HermesKey, _ agent: String) -> HermesKeyAgent? {
        key.agents.first { $0.profile_id == agent }
    }

    static func holders(_ key: HermesKey, among agents: [String]) -> [String] {
        agents.filter { entry(key, $0)?.isSet == true }
    }

    /// A password manager's or an administrator's: it can't be changed.
    static func isLocked(_ entry: HermesKeyAgent?) -> Bool {
        entry?.isSet == true && (entry?.from == "password_manager" || entry?.from == "administrator")
    }

    static func writable(_ key: HermesKey, among agents: [String]) -> [String] {
        agents.filter { !isLocked(entry(key, $0)) }
    }

    /// Only what's in the agent's own key file can be removed.
    static func removable(_ key: HermesKey, among agents: [String]) -> [String] {
        agents.filter { entry(key, $0).map { $0.isSet && $0.from == nil } == true }
    }

    /// They hold different keys.
    static func differs(_ key: HermesKey, among agents: [String]) -> Bool {
        key.same == false && holders(key, among: agents).count > 1
    }

    /// What's at the end of a row.
    enum Mark: Equatable {
        case add
        case different
        case last4(String)
        /// Set, with no characters to show.
        case hidden
    }

    static func mark(_ key: HermesKey, among agents: [String]) -> Mark {
        let have = holders(key, among: agents)
        if have.isEmpty { return .add }
        if differs(key, among: agents) { return .different }
        if let last = have.compactMap({ entry(key, $0)?.last4 }).first { return .last4(last) }
        return .hidden
    }

    static func dots(_ last4: String?) -> String { last4.map { "•••• \($0)" } ?? "••••" }
}

enum KeysText {
    static let neverShown = "A saved key is never shown again. Replace it or remove it."
    static let locked = "The API keys your agents use. Unlock with Face ID or your iPhone passcode."
    static let onePerBot = "Two agents can't share one bot, so this is saved for one agent at a time."
    static let outsideNote = "Set on the computer: you can replace it here, but not remove it."
    static let lockedNote = "A key from your password manager, or locked by an administrator, can't be changed here."
    static let signedInNote = "Also signed in another way: removing the key doesn't stop that agent using the service."
    static let ownNameWords = "Call it what you like, such as the service it's for."
    static let checkingName = "Checking the name…"
    static let useTyped = "Use what I typed"
    static let giveToAll = "Give to All Agents"
    static let lostSharing = "The connection dropped, so Lekora can't tell whether they got it. Go back and pull down to check."
    static let replaceIt = "Replace it"
    static let addSecond = "Add as a second one"

    static func savesAs(_ name: String, _ title: String) -> String { "Saves as \(name) (\(title))." }
    static func alreadySaved(_ title: String, _ agents: [String]) -> String {
        "\(VaultText.names(agents)) already \(agents.count == 1 ? "has" : "have") a \(title) key."
    }
    static func savedAs(_ name: String, _ title: String) -> String { "Saved as \(name) (\(title))" }
    static let lostSaving = "The connection dropped, so Lekora can't tell whether it was saved. Check the key before saving again."
    static let lostRemoving = "The connection dropped, so Lekora can't tell whether it was removed. Go back and pull down to check."

    /// The line under a key's name. `agent`: the one shown, nil for all.
    static func who(_ key: HermesKey, agent: String?, agents: [String], name: (String) -> String) -> String {
        if let agent {
            return state(KeysList.entry(key, agent), inRow: true)
        }
        let have = KeysList.holders(key, among: agents)
        let words: String
        if have.isEmpty {
            words = "Not set"
        } else if agents.count == 1 {
            words = "Set"
        } else if have.count == agents.count {
            words = "All \(agents.count) agents"
        } else if have.count == 1 {
            words = "\(name(have[0])) only"
        } else {
            words = "\(have.count) of \(agents.count) agents"
        }
        return key.isOwn && !have.isEmpty ? "Added by you · \(words)" : words
    }

    /// One agent's state for a key. `inRow`: said without the last characters, which the row shows at its end.
    static func state(_ entry: HermesKeyAgent?, inRow: Bool = false) -> String {
        var words: String
        if let entry, entry.isSet {
            switch entry.from {
            case "outside": words = "Set on the computer"
            case "password_manager": words = "From your password manager"
            case "administrator": words = "Locked by an administrator"
            default: words = inRow ? "Set" : entry.last4.map { KeysList.dots($0) } ?? "Set"
            }
        } else {
            words = "Not set"
        }
        if entry?.signed_in == true { words += " · Also signed in another way" }
        return words
    }

    /// The value of the "Who can use it" row. `chosen`: those ticked, in the agents' order.
    static func whoCan(_ chosen: [String], of all: Int) -> String {
        if chosen.isEmpty { return "Nobody" }
        if chosen.count == all { return "All agents" }
        return chosen.count == 1 ? chosen[0] : "\(chosen.count) of \(all) agents"
    }

    static let differ = "Your agents have different keys saved for this."
    /// Whom a change is for, in a question before it: "every agent", or their names.
    static func whom(_ agents: [String], of all: Int) -> String {
        agents.count == all ? "every agent" : VaultText.names(agents)
    }
    static func replaceTitle(_ whom: String) -> String { "Replace it for \(whom)?" }
    static func replaces(_ whom: String) -> String { "This replaces it for \(whom). They have different keys now." }

    static func managed(_ agents: [String]) -> String {
        "\(VaultText.names(agents)) \(agents.count == 1 ? "gets" : "get") this from a password manager or an administrator, so it isn't changed."
    }

    /// A name with underscores (HOME_SERVER_TOKEN) wraps between any two characters: a hyphen added by the screen
    /// would read as part of it. Other words wrap as usual.
    static func shown(_ label: String) -> String {
        label.split(separator: " ", omittingEmptySubsequences: false)
            .map { $0.contains("_") ? VaultText.wrappingAnywhere(String($0)) : String($0) }
            .joined(separator: " ")
    }

    /// Asked before the others are given a key, naming them.
    static func giveTitle(_ label: String, to agents: [String]) -> String {
        "Give \(label) to \(VaultText.names(agents))?"
    }

    static func giving(_ agents: [String]) -> String {
        "\(agents.count == 1 ? "It" : "They") can use it too. Your Hermes computer keeps a backup."
    }

    /// Asked before a removal, naming the agents.
    static func removeTitle(_ label: String, from agents: [String]) -> String {
        agents.isEmpty ? "Remove \(label)?" : "Remove \(label) from \(VaultText.names(agents))?"
    }

    static func removing(signedIn: [String], stays: [String], everyone: Bool = false) -> String {
        var words = (everyone ? "This removes it for every agent. " : "")
            + "The key is taken out of Hermes. Your Hermes computer keeps a backup."
        if !signedIn.isEmpty {
            words += " \(VaultText.names(signedIn)) \(signedIn.count == 1 ? "is" : "are") also signed in another way and can still use the service."
        }
        if !stays.isEmpty { words += " It stays for \(VaultText.names(stays)), where it isn't Lekora's to remove." }
        return words
    }

    static func restart(_ labels: [String], _ agents: [String]) -> String {
        "Restart Hermes to finish. The change to \(VaultText.names(labels)) isn't in use yet for \(VaultText.names(agents))."
    }

    static func failed(_ label: String, _ agent: String, _ reason: String) -> String {
        "Couldn't change \(label) for \(agent): \(reason)"
    }

    static func unreadable(_ agents: [String]) -> String {
        "Couldn't read the keys of \(VaultText.names(agents)), so what's only there isn't listed."
    }

    static let oldKeyInChat = "A chat where you picked a model keeps the old key. Start a new chat, or restart Hermes."
    static let toolInChat = "A tool that appears because of this key may be missing from an open chat. Start a new chat."

    /// What else is true after a change (docs/keys.md, "When a change takes effect"). `done`: the agents it
    /// was made for.
    static func newChatNotes(group: String, saved: Bool, before: HermesKey?, done: [String]) -> [String] {
        let had = done.map { id in before.map { KeysList.entry($0, id)?.isSet == true } ?? false }
        var notes: [String] = []
        if group == "models", had.contains(true) { notes.append(oldKeyInChat) }
        if saved, group == "tools" || group == "skills", had.contains(false) { notes.append(toolInChat) }
        return notes
    }

    /// Plain words. The plugin's reasons never carry anything that was typed; anything else (a reply that can't
    /// be read) gets fixed words.
    static func problem(_ error: Error) -> String {
        if error is KeysModel.Locked { return "Keys is locked." }
        guard let refusal = error as? HostError else { return "Your Hermes instance didn't answer as expected." }
        return refusal.reason.isEmpty ? "Hermes couldn't do that with the key." : refusal.reason
    }

    // MARK: - What can be typed

    static let labelLimit = 60

    /// What you called it, as it's asked about and sent. Nothing inside it is changed.
    static func label(_ typed: String) -> String { typed.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    /// Counted as the computer counts (by code points).
    static func labelFits(_ label: String) -> Bool { (1...labelLimit).contains(label.unicodeScalars.count) }

    static func labelProblem(_ typed: String) -> String? {
        label(typed).unicodeScalars.count > labelLimit ? "That name is too long." : nil
    }

    static let nameLimit = 64
    /// The computer never writes a name that starts like this, so one of your own is put after `MY_`.
    private static let refusedStarts = ["API_SERVER_", "GATEWAY_", "WEBHOOK_", "TERMINAL_", "LEKORA_", "HERMES_",
                                        "LD_", "DYLD_", "GIT_", "PYTHON", "NODE_", "NPM_", "SSH_", "BASH_", "XDG_",
                                        "SUDO_", "IDP_"]
    /// How a key's name ends (the longer ones first, where one ends another).
    static let endings = ["_API_KEY", "_KEY_ID", "_KEY", "_TOKEN", "_SECRET", "_PASSWORD"]

    static func cut(_ name: String, to length: Int) -> String {
        var cut = String(name.prefix(max(0, length)))
        while cut.hasSuffix("_") { cut.removeLast() }
        return cut
    }

    /// The name for what you typed, without asking anyone, made as the computer makes it: capitals and
    /// underscores, ending in `_API_KEY` unless it ends like a key already. "Home server token" →
    /// HOME_SERVER_TOKEN, "garage door" → GARAGE_DOOR_API_KEY.
    static func derivedName(_ label: String) -> String {
        let words = label.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let unaccented = words.decomposedStringWithCompatibilityMapping.unicodeScalars
            .filter { $0.properties.canonicalCombiningClass == .notReordered }
        let plain = String(String.UnicodeScalarView(unaccented))
            .replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "\u{2019}", with: "")
        var stem = plain.uppercased().split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.joined(separator: "_")
        // Told apart by a mark of the words, when they have letters a name can't.
        let mark = SHA256.hash(data: Data(words.utf8)).prefix(4).map { String(format: "%02X", $0) }.joined()
        if stem.isEmpty || plain.contains(where: { !$0.isASCII && ($0.isLetter || $0.isNumber) }) {
            stem = stem.isEmpty ? mark : "\(stem)_\(mark)"
        }
        if stem.first?.isLetter != true { stem = "MY_" + stem }

        func fit(_ stem: String) -> String {
            if endings.contains(where: stem.hasSuffix), stem.count <= nameLimit { return stem }
            let bare = stem.replacingOccurrences(of: "_API_?KEY(?=_|$)", with: "", options: .regularExpression)
                .replacingOccurrences(of: "_API$", with: "", options: .regularExpression)
            return cut(bare, to: nameLimit - "_API_KEY".count) + "_API_KEY"
        }
        func refused(_ name: String) -> Bool {
            name == "SUDO_PASSWORD" || refusedStarts.contains(where: name.hasPrefix)
        }
        return [fit(stem), fit("MY_" + stem)].first { !refused($0) } ?? fit("MY_" + mark)
    }

    /// A key as it's sent.
    static func sent(_ typed: String) -> String { typed.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// What's wrong with what was typed. Never repeats any of it.
    static func valueProblem(_ typed: String, for name: String) -> String? {
        let value = sent(typed)
        guard !value.isEmpty else { return nil }
        if value.utf8.count > 4096 { return "That's too long to be a key." }
        if !value.unicodeScalars.allSatisfy({ (32...126).contains($0.value) }) {
            return "A key can't have line breaks or special characters. Check what you pasted."
        }
        if value.contains(" "), !name.hasSuffix("_PASSWORD") { return "A key can't have spaces. Check what you pasted." }
        if value.contains("${") { return "A key can't contain ${." }
        return nil
    }
}
