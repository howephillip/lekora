import SwiftUI

// What the Skills pages share (docs/skills.md): the words for a skill, what the list shows and in which
// order, a SKILL.md taken apart, and its instructions as readable text.

// MARK: - Where a skill came from

/// Where a skill came from, over all the agents that have it.
enum SkillKind: String, CaseIterable, Hashable {
    /// In the list's order: what you made or added first.
    case made, catalog, shared, lekora, builtIn

    init(source: String) {
        switch source {
        case "local": self = .made
        case "hub": self = .catalog
        case "lekora": self = .lekora
        case "builtin": self = .builtIn
        default: self = .shared
        }
    }

    var title: String {
        switch self {
        case .made: return "Made Here"
        case .catalog: return "From the Catalog"
        case .shared: return "Shared"
        case .lekora: return "From Lekora"
        case .builtIn: return "Built In"
        }
    }

    var symbol: String {
        switch self {
        case .made: return "hammer.fill"
        case .catalog: return "books.vertical.fill"
        case .shared: return "folder.fill"
        case .lekora: return "bird.fill"
        case .builtIn: return "shippingbox.fill"
        }
    }

    var tint: Color {
        switch self {
        case .made: return KanbanBoard.sand
        case .catalog: return KanbanBoard.ocean
        case .shared: return KanbanBoard.plum
        case .lekora: return LK.Palette.accent
        case .builtIn: return KanbanBoard.slate
        }
    }

    /// One plain sentence for the skill's own page.
    var words: String {
        switch self {
        case .made: return "Made on this Hermes instance, by you or an agent."
        case .catalog: return "Added from Hermes' catalog, which keeps it up to date."
        case .shared: return "Shared on this Hermes instance."
        case .lekora: return "Lets agents use Lekora's artifacts and files. Lekora keeps it up to date."
        case .builtIn: return "Comes with Hermes."
        }
    }
}

extension SharedSkill {
    /// A copy given to another agent counts as "local" there, so where it first came from wins.
    var kind: SkillKind {
        let kinds = Set(agents.map { SkillKind(source: $0.source) })
        return [SkillKind.lekora, .builtIn, .catalog, .shared].first(where: kinds.contains) ?? .made
    }

    /// Readable: "Apple Notes" for apple-notes.
    var title: String { LKSkillText.title(name) }
    /// What it's for, or "" when its file doesn't say it on one line.
    var words: String { LKSkillText.description(description) }
}

// MARK: - The list

/// What the Skills page shows: pure, so it can be tested.
enum SkillList {
    enum Filter: Hashable {
        case all, kind(SkillKind), off

        var title: String {
            switch self {
            case .all: return "All"
            case .kind(.catalog): return "Catalog"
            case .kind(let kind): return kind.title
            case .off: return "Off"
            }
        }
    }

    struct Chip: Equatable, Identifiable {
        let filter: Filter
        let count: Int
        var id: Filter { filter }
    }

    struct Group: Equatable, Identifiable {
        let id: String
        let kind: SkillKind
        /// Built-in ones come by category.
        let category: String?
        let skills: [SharedSkill]
    }

    /// The agents a skill is off for (only `agent`, when one is chosen).
    static func off(_ skill: SharedSkill, agent: String? = nil) -> [String] {
        skill.agents.filter { !$0.enabled && (agent == nil || $0.profile_id == agent) }.map(\.profile_id)
    }

    /// "Off", "Off for Ted", "Off for 3 agents"; nil when it's on for everyone who has it.
    static func offWords(_ skill: SharedSkill, agent: String? = nil, name: (String) -> String) -> String? {
        let off = off(skill, agent: agent)
        guard let first = off.first else { return nil }
        if agent != nil || off.count == skill.agents.count { return "Off" }
        return off.count == 1 ? "Off for \(name(first))" : "Off for \(off.count) agents"
    }

    static func matches(_ skill: SharedSkill, _ filter: Filter, agent: String? = nil) -> Bool {
        if let agent, !skill.agents.contains(where: { $0.profile_id == agent }) { return false }
        switch filter {
        case .all: return true
        case .kind(let kind): return skill.kind == kind
        case .off: return !off(skill, agent: agent).isEmpty
        }
    }

    /// Ways to narrow it down, only those that show something. (Lekora's own is a single skill: no chip.)
    static func chips(_ skills: [SharedSkill], agent: String? = nil, chosen: Filter = .all) -> [Chip] {
        let filters: [Filter] = [.all, .kind(.made), .kind(.catalog), .kind(.shared), .kind(.builtIn), .off]
        let chips = filters.map { filter in Chip(filter: filter, count: skills.filter { matches($0, filter, agent: agent) }.count) }
            .filter { $0.count > 0 || $0.filter == .all || $0.filter == chosen }
        return chips.count > 2 || chosen != .all ? chips : []
    }

    /// How many skills each agent has.
    static func counts(_ skills: [SharedSkill]) -> [String: Int] {
        skills.flatMap(\.agents).reduce(into: [:]) { $0[$1.profile_id, default: 0] += 1 }
    }

    /// What you made or added first, then Hermes' own by category ("Other" last).
    static func groups(_ skills: [SharedSkill]) -> [Group] {
        SkillKind.allCases.flatMap { kind -> [Group] in
            let mine = sorted(skills.filter { $0.kind == kind })
            guard !mine.isEmpty else { return [] }
            guard kind == .builtIn else { return [Group(id: kind.rawValue, kind: kind, category: nil, skills: mine)] }
            let by = Dictionary(grouping: mine) { $0.category?.isEmpty == false ? $0.category! : "other" }
            return by.keys.sorted { ($0 == "other" ? 1 : 0, $0) < ($1 == "other" ? 1 : 0, $1) }.map {
                Group(id: "\(kind.rawValue)/\($0)", kind: kind, category: LKSkillText.title($0), skills: by[$0] ?? [])
            }
        }
    }

    /// A long group shows its first few; folding away a single one isn't worth a tap.
    static func shown(_ count: Int, limit: Int, open: Bool) -> Int {
        open || count <= limit + 1 ? count : limit
    }

    /// Every word, anywhere: name, what it's for, category, agents. Names that match come first.
    static func search(_ skills: [SharedSkill], _ query: String, agentName: (String) -> String) -> [SharedSkill] {
        let found = skills.filter { skill in
            LKModelText.matches(query, in: [skill.name, skill.title, skill.words, skill.category, skill.kind.title]
                                + skill.agents.map { agentName($0.profile_id) })
        }
        let named = found.filter { LKModelText.matches(query, in: [$0.name, $0.title]) }
        let names = Set(named.map(\.name))
        return sorted(named) + sorted(found.filter { !names.contains($0.name) })
    }

    private static func sorted(_ skills: [SharedSkill]) -> [SharedSkill] {
        skills.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
}

// MARK: - Words

enum LKSkillText {
    static func source(_ source: String) -> String { SkillKind(source: source).title }

    private static let spelled = [
        "ai": "AI", "api": "API", "apis": "APIs", "arxiv": "arXiv", "ascii": "ASCII", "cli": "CLI", "comfyui": "ComfyUI", "css": "CSS", "csv": "CSV", "devops": "DevOps", "findmy": "Find My",
        "gif": "GIF", "github": "GitHub", "html": "HTML", "imessage": "iMessage", "ios": "iOS", "json": "JSON", "llm": "LLM",
        "macos": "macOS", "mcp": "MCP", "ml": "ML", "mlops": "MLOps", "ocr": "OCR", "openai": "OpenAI", "pdf": "PDF", "rss": "RSS",
        "seo": "SEO", "sql": "SQL", "tts": "TTS", "tv": "TV", "ui": "UI", "url": "URL", "ux": "UX", "youtube": "YouTube",
    ]
    private static let small: Set<String> = ["a", "an", "and", "for", "from", "in", "of", "on", "or", "the", "to", "with"]

    /// "apple-notes" → "Apple Notes", "pdf_tools" → "PDF Tools".
    static func title(_ name: String) -> String {
        let words = name.split { "-_ ".contains($0) }.map(String.init)
        guard !words.isEmpty else { return name }
        return words.enumerated().map { index, word in
            if let known = spelled[word.lowercased()] { return known }
            if word != word.lowercased() || (index > 0 && small.contains(word)) { return word }
            return word.prefix(1).uppercased() + word.dropFirst()
        }.joined(separator: " ")
    }

    /// A header that says it over several lines arrives as just its mark (">").
    static func description(_ text: String) -> String {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return SkillDocument.isBlockMark(clean) ? "" : clean
    }

    /// The name Hermes keeps it under: "Weekly Review!" → "weekly-review".
    static func slug(_ name: String) -> String {
        let plain = name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US")).lowercased()
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789._-")
        var out = ""
        for character in plain {
            let next: Character = allowed.contains(character) ? character : "-"
            if next == "-", out.hasSuffix("-") { continue }
            out.append(next)
        }
        let edges = CharacterSet(charactersIn: "-._")
        return String(out.trimmingCharacters(in: edges).prefix(64)).trimmingCharacters(in: edges)
    }

    /// Who it's for, in a sentence: "everyone", "Home and Ted", "5 agents".
    static func who(_ names: [String], of total: Int) -> String {
        if names.count == total && total > 1 { return "everyone" }
        return names.count > 3 ? "\(names.count) agents" : names.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
    }

    // MARK: Removing

    /// What removing it does, by where each copy came from.
    static func removing(_ agents: [(name: String, source: String)]) -> String {
        var out: [String] = []
        let hub = agents.filter { $0.source == "hub" }.map(\.name)
        let rest = agents.filter { $0.source != "hub" }
        if !hub.isEmpty { out.append("Hermes uninstalls it from \(who(hub, of: 0)).") }
        if !rest.isEmpty {
            let whose = hub.isEmpty ? "It's" : "For \(who(rest.map(\.name), of: 0)) it's"
            if rest.contains(where: { $0.source == "builtin" }) {
                out.append("\(whose) moved to a backup on the Hermes instance and Hermes won't add it back. Turning it off is usually better.")
            } else {
                out.append("\(whose) moved to a backup on the Hermes instance, so it isn't lost.")
            }
        }
        return out.joined(separator: " ")
    }

    // MARK: The catalog

    static func trust(_ level: String) -> String {
        switch level {
        case "builtin": return "Official"
        case "trusted": return "Trusted"
        case "agent-created": return "Agent-made"
        default: return "Community"
        }
    }

    static func trustWords(_ level: String) -> String {
        switch level {
        case "builtin": return "From Hermes' own collection."
        case "trusted": return "From a publisher Hermes trusts."
        case "agent-created": return "Made by an AI agent."
        default: return "Anyone can add these, so look at the safety check first."
        }
    }

    static func trustSymbol(_ level: String) -> String {
        switch level {
        case "builtin": return "checkmark.seal.fill"
        case "trusted": return "hand.thumbsup.fill"
        case "agent-created": return "cpu"
        default: return "person.2.fill"
        }
    }

    static func trustTint(_ level: String) -> Color {
        switch level {
        case "builtin": return LK.Palette.accent
        case "trusted": return KanbanBoard.ocean
        case "agent-created": return KanbanBoard.plum
        default: return KanbanBoard.sand
        }
    }

    /// Official first, then trusted, then the rest; within each, in the catalog's order.
    static func byTrust(_ results: [CatalogSkill]) -> [CatalogSkill] {
        let rank = ["builtin": 0, "trusted": 1]
        return results.enumerated().sorted {
            (rank[$0.element.trust_level] ?? 2, $0.offset) < (rank[$1.element.trust_level] ?? 2, $1.offset)
        }.map(\.element)
    }

    // MARK: The safety check

    static func verdict(_ verdict: String?) -> String {
        switch verdict {
        case "safe": return "Safe"
        case "caution": return "Caution"
        case "dangerous": return "Dangerous"
        default: return "Unknown"
        }
    }

    static func verdictSymbol(_ verdict: String?) -> String {
        switch verdict {
        case "safe": return "checkmark.shield.fill"
        case "dangerous": return "xmark.shield.fill"
        default: return "exclamationmark.shield.fill"
        }
    }

    static func verdictTint(_ verdict: String?) -> Color {
        switch verdict {
        case "safe": return LK.Palette.success
        case "dangerous": return LK.Palette.danger
        default: return LK.Palette.warning
        }
    }

    /// The verdict as you'd say it.
    static func verdictTitle(_ scan: SkillScan) -> String {
        if scan.policy == "block" { return "Hermes Won't Install It" }
        switch scan.verdict {
        case "safe": return "Looks Safe"
        case "caution": return "Look Before You Add It"
        case "dangerous": return "Dangerous"
        default: return "Hermes Isn't Sure"
        }
    }

    static func verdictWords(_ scan: SkillScan) -> String {
        let count = scan.findings.count
        let things = count == 1 ? "1 thing" : "\(count) things"
        switch scan.verdict {
        case "safe":
            return count == 0 ? "Hermes read through it and found nothing to worry about."
                : "Hermes read through it. It noted \(things), nothing serious."
        case "dangerous":
            return count == 0 ? "Hermes thinks it could do harm." : "Hermes found \(things) that could do harm."
        case "caution":
            return count == 0 ? "Hermes thinks it needs a closer look."
                : "Hermes found \(things) worth a look. Good skills can have these too: check that they fit what it's for."
        default:
            return "Hermes couldn't tell whether it's safe."
        }
    }

    static func severity(_ severity: String) -> String {
        switch severity.lowercased() {
        case "critical": return "Very serious"
        case "high": return "Serious"
        case "medium": return "Worth a look"
        default: return "Minor"
        }
    }

    static func severityTint(_ severity: String) -> Color {
        switch severity.lowercased() {
        case "critical", "high": return LK.Palette.danger
        case "medium": return LK.Palette.warning
        default: return .secondary
        }
    }

    /// Hermes' kinds of findings, in plain words; nil for one we don't know.
    static func finding(_ category: String?) -> String? {
        switch category {
        case "exfiltration": return "Could send your data somewhere"
        case "injection": return "Could steer the agent against your wishes"
        case "destructive": return "Could delete or overwrite things"
        case "persistence": return "Could keep itself running"
        case "network": return "Makes unusual connections"
        case "obfuscation": return "Hides part of what it does"
        case "execution": return "Runs programs"
        case "traversal": return "Reaches files outside its own folder"
        case "supply_chain": return "Downloads other software"
        case "privilege_escalation": return "Asks for more control of the machine"
        case "credential_exposure": return "Has a password or key written in it"
        default: return nil
        }
    }

    /// The most serious first.
    static func bySeverity(_ findings: [SkillScan.Finding]) -> [SkillScan.Finding] {
        let rank = ["critical": 0, "high": 1, "medium": 2]
        return findings.enumerated().sorted {
            (rank[$0.element.severity.lowercased()] ?? 3, $0.offset) < (rank[$1.element.severity.lowercased()] ?? 3, $1.offset)
        }.map(\.element)
    }
}

/// Why something on a skill didn't work, in the instance's words.
struct SkillsFailure: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

// MARK: - A SKILL.md, taken apart

/// A skill's file: its header (name, what it's for, and lines Lekora leaves alone) and its instructions.
struct SkillDocument: Equatable {
    static let descriptionLimit = 60

    private(set) var header: [String]
    var body: String

    /// nil when it has no header.
    init?(_ content: String) {
        let text = content.replacingOccurrences(of: "\r\n", with: "\n")
        guard text.hasPrefix("---") else { return nil }
        let start = text.index(text.startIndex, offsetBy: 3)
        guard let end = text.range(of: "\n---", range: start..<text.endIndex) else { return nil }
        header = text[start..<end.lowerBound].split(separator: "\n", omittingEmptySubsequences: false).dropFirst().map(String.init)
        let rest = text[end.upperBound...]
        let after = rest.firstIndex(of: "\n").map { rest[rest.index(after: $0)...] } ?? ""
        body = String(after.drop { $0 == "\n" })
    }

    init(name: String, description: String, body: String) {
        header = []
        self.body = body
        set("name", name, quoted: false)
        set("description", description)
        header.append("version: 1.0.0")
    }

    var content: String { "---\n" + header.joined(separator: "\n") + "\n---\n\n" + body + (body.hasSuffix("\n") ? "" : "\n") }

    static func isBlockMark(_ value: String) -> Bool { [">", "|", ">-", "|-", ">+", "|+"].contains(value) }

    /// The key's line and the lines that belong to it (indented under it).
    private func lines(of key: String) -> Range<Int>? {
        guard let first = header.firstIndex(where: { $0.hasPrefix(key + ":") }) else { return nil }
        var end = first + 1
        while end < header.count, header[end].hasPrefix(" ") || header[end].hasPrefix("\t") { end += 1 }
        return first..<end
    }

    /// Written over several lines (Hermes' limit on its length isn't checked then).
    func isBlock(_ key: String) -> Bool {
        guard let lines = lines(of: key) else { return false }
        return Self.isBlockMark(header[lines.lowerBound].dropFirst(key.count + 1).trimmingCharacters(in: .whitespaces))
    }

    func value(_ key: String) -> String? {
        guard let lines = lines(of: key) else { return nil }
        let first = header[lines.lowerBound].dropFirst(key.count + 1).trimmingCharacters(in: .whitespaces)
        let more = header[lines.dropFirst()].map { $0.trimmingCharacters(in: .whitespaces) }
        let value = ((Self.isBlockMark(first) ? [] : [first]) + more).filter { !$0.isEmpty }.joined(separator: " ")
        guard value.count >= 2, let quote = value.first, quote == value.last else { return value }
        let inside = String(value.dropFirst().dropLast())
        if quote == "'" { return inside.replacingOccurrences(of: "''", with: "'") }
        if quote == "\"" { return inside.replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\") }
        return value
    }

    mutating func set(_ key: String, _ value: String, quoted: Bool = true) {
        let clean = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        // Double quotes, unless what's inside would need escaping.
        let plain = !clean.contains("\"") && !clean.contains("\\")
        let written = !quoted ? clean : plain ? "\"\(clean)\"" : "'" + clean.replacingOccurrences(of: "'", with: "''") + "'"
        if let lines = lines(of: key) {
            header.replaceSubrange(lines, with: ["\(key): \(written)"])
        } else {
            header.insert("\(key): \(written)", at: key == "name" ? 0 : min(1, header.count))
        }
    }
}

// MARK: - Instructions, as readable text

/// A piece of Markdown, as the app shows it natively.
enum SkillBlock: Equatable {
    case heading(Int, String)
    case paragraph(String)
    case item(depth: Int, marker: String, text: String)
    case quote(String)
    case code(String)
    case table([[String]])
    case rule

    /// About how much there is to read.
    var weight: Int {
        switch self {
        case .heading(_, let text): return text.count + 40
        case .paragraph(let text), .quote(let text), .item(_, _, let text): return text.count + 25
        case .code(let text): return max(text.count, text.split(separator: "\n", omittingEmptySubsequences: false).count * 45)
        case .table(let rows): return rows.count * 60
        case .rule: return 10
        }
    }

    /// How many blocks to show before "Show All": about a screen's worth; all of them when little is left.
    static func folded(_ blocks: [SkillBlock], weight limit: Int = 900) -> Int {
        var total = 0
        for (index, block) in blocks.enumerated() {
            total += block.weight
            if total > limit, index > 0 {
                let left = blocks[index...].reduce(0) { $0 + $1.weight }
                if left < limit / 3 { return blocks.count }
                // Not a heading as the last thing you see.
                if index > 1, case .heading = blocks[index - 1] { return index - 1 }
                return index
            }
        }
        return blocks.count
    }

    static func parse(_ source: String) -> [SkillBlock] {
        var out: [SkillBlock] = []
        var paragraph: [String] = []
        /// Indents of the lists we're in, outermost first.
        var indents: [Int] = []
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var at = 0

        func flush() {
            if !paragraph.isEmpty { out.append(.paragraph(paragraph.joined(separator: " "))) }
            paragraph = []
        }

        while at < lines.count {
            let line = lines[at]
            let text = line.trimmingCharacters(in: .whitespaces)
            at += 1
            if text.hasPrefix("```") || text.hasPrefix("~~~") {
                flush()
                let fence = String(text.prefix(3)), indent = Markdown.indent(line)
                var code: [String] = []
                while at < lines.count, !lines[at].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                    code.append(String(lines[at].dropFirst(min(indent, Markdown.indent(lines[at])))))
                    at += 1
                }
                at += 1
                out.append(.code(code.joined(separator: "\n")))
            } else if text.isEmpty {
                flush()
            } else if let heading = Markdown.heading(text) {
                flush()
                indents = []
                out.append(.heading(heading.level, heading.text))
            } else if Markdown.isRule(text) {
                flush()
                out.append(.rule)
            } else if text.hasPrefix(">") {
                flush()
                let words = text.dropFirst().trimmingCharacters(in: .whitespaces)
                if case .quote(let before)? = out.last, at > 1, lines[at - 2].trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                    out[out.count - 1] = .quote(before + (words.isEmpty ? "\n" : before.hasSuffix("\n") ? words : " " + words))
                } else {
                    out.append(.quote(words))
                }
            } else if let item = Markdown.listItem(line) {
                flush()
                let indent = Markdown.indent(line)
                while let last = indents.last, indent < last { indents.removeLast() }
                if indents.last.map({ indent > $0 }) ?? true { indents.append(indent) }
                var marker = item.ordered ? text.prefix { $0.isNumber } + "." : "•"
                var words = item.text.trimmingCharacters(in: .whitespaces)
                for (mark, box) in [("[ ] ", "☐"), ("[x] ", "☑"), ("[X] ", "☑")] where words.hasPrefix(mark) {
                    marker = box
                    words = String(words.dropFirst(4))
                }
                out.append(.item(depth: min(indents.count - 1, 3), marker: String(marker), text: words))
            } else if text.hasPrefix("|"), at < lines.count, Markdown.isTableDivider(lines[at]) {
                flush()
                var rows = [Markdown.cells(text)]
                at += 1
                while at < lines.count, lines[at].trimmingCharacters(in: .whitespaces).hasPrefix("|") {
                    rows.append(Markdown.cells(lines[at]))
                    at += 1
                }
                out.append(.table(rows))
            } else if paragraph.isEmpty, Markdown.indent(line) >= 2, at > 1, !lines[at - 2].trimmingCharacters(in: .whitespaces).isEmpty,
                      case .item(let depth, let marker, let before)? = out.last {
                // The rest of a list item, on its next line.
                out[out.count - 1] = .item(depth: depth, marker: marker, text: before + " " + text)
            } else {
                paragraph.append(text)
            }
        }
        flush()
        return out
    }
}

/// A skill's instructions as text you'd want to read; a long one is folded.
struct SkillInstructions: View {
    private let blocks: [SkillBlock]
    private let folded: Int
    @State private var open = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(_ markdown: String) {
        blocks = SkillBlock.parse(markdown)
        folded = SkillBlock.folded(blocks)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.prefix(open ? blocks.count : folded).enumerated()), id: \.offset) { index, block in
                view(block, first: index == 0)
            }
            if folded < blocks.count {
                Button {
                    withAnimation(LK.Motion.respecting(reduceMotion, LK.Motion.snap)) { open.toggle() }
                } label: {
                    Text(open ? "Show Less" : "Show All").font(LK.Typography.subheadline.weight(.semibold))
                        .foregroundStyle(LK.Palette.accent)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.bottom, -10)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func words(_ text: String) -> some View {
        Text(LKMessageBubble.markdown(text)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func view(_ block: SkillBlock, first: Bool) -> some View {
        switch block {
        case .heading(let level, let text):
            words(text)
                .font(level == 1 ? .title3.weight(.semibold) : level == 2 ? LK.Typography.headline : LK.Typography.subheadline.weight(.semibold))
                .padding(.top, first ? 0 : level < 3 ? 10 : 4)
                .accessibilityAddTraits(.isHeader)
        case .paragraph(let text):
            words(text).font(LK.Typography.callout)
        case .item(let depth, let marker, let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(marker).monospacedDigit().foregroundStyle(.secondary)
                words(text)
            }
            .font(LK.Typography.callout)
            .padding(.leading, CGFloat(depth) * 16)
            .accessibilityElement(children: .combine)
        case .quote(let text):
            words(text).font(LK.Typography.callout).foregroundStyle(.secondary)
                .padding(.leading, 12)
                .overlay(alignment: .leading) { Capsule().fill(.quaternary).frame(width: 3) }
        case .code(let text):
            ScrollView(.horizontal, showsIndicators: false) {
                Text(text).font(.footnote.monospaced()).textSelection(.enabled).padding(10)
            }
            .background(LK.Canvas.page, in: RoundedRectangle(cornerRadius: LK.Radius.small, style: .continuous))
        case .table(let rows):
            ScrollView(.horizontal, showsIndicators: false) {
                Grid(alignment: .topLeading, horizontalSpacing: 16, verticalSpacing: 8) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        GridRow {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                words(cell).fontWeight(index == 0 ? .semibold : .regular).frame(maxWidth: 220, alignment: .leading)
                            }
                        }
                        if index == 0 { Divider() }
                    }
                }
                .font(LK.Typography.footnote)
                .padding(10)
            }
            .background(LK.Canvas.page, in: RoundedRectangle(cornerRadius: LK.Radius.small, style: .continuous))
        case .rule:
            Divider()
        }
    }
}

// MARK: - Small views

extension View {
    /// A button in the bar at the bottom: what's under it doesn't show through when it can't be used yet,
    /// and at the largest text sizes it leaves room for the page.
    func skillBarButton() -> some View {
        background(LK.Canvas.page, in: Capsule()).dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }
}

/// Where a skill came from, as a round symbol.
struct SkillSymbol: View {
    let symbol: String
    let tint: Color
    var size: CGFloat = 56

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.42, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(tint.opacity(0.16), in: Circle())
            .accessibilityHidden(true)
    }
}

/// The top of a skill's page: a symbol, its name large, small tags, what it's for.
struct SkillHeader<Tags: View>: View {
    let symbol: String
    let tint: Color
    let title: String
    let words: String
    @ViewBuilder let tags: Tags
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: LK.Spacing.md))
            : AnyLayout(HStackLayout(alignment: .top, spacing: LK.Spacing.lg))
        layout {
            SkillSymbol(symbol: symbol, tint: tint)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(LK.Typography.title).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                LKFlow(spacing: 6, lineSpacing: 6) { tags }
                if !words.isEmpty {
                    Text(words).font(LK.Typography.subheadline).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 4)
        .padding(.top, LK.Spacing.sm)
    }
}
