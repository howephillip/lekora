import Foundation

/// A CSV or TSV file as a table (docs/file-viewer.md). Its cells are data: whatever is in them is shown as it's written.
struct FileTable: Equatable, Sendable {
    let header: [String]
    /// The rows shown, without the header.
    let rows: [[String]]
    /// Every row in the file, without the header; nil when the file is too long to count them.
    let allRows: Int?
    let allColumns: Int

    static let mostRows = 2_000
    static let mostColumns = 200
    /// Wide tables show fewer rows: this many cells still scroll well on a phone.
    static let mostCells = 100_000
    /// Longer cells end in "…" (Show Source has all of it).
    static let mostLetters = 2_000

    /// nil: it can't be read as a table (nothing separates it, or a quote never closes).
    init?(_ text: FileText) {
        guard let separator = Self.separator(in: text.text, more: text.cut) else { return nil }
        var read = Self.parse(text.text, separator: separator, keep: Self.mostRows + 1)
        guard !read.open || text.cut else { return nil }
        if text.cut, read.rows.count == read.count, read.count > 1 { read.rows.removeLast() }  // cut off in the middle
        guard let first = read.rows.first else { return nil }
        allColumns = read.rows.reduce(0) { max($0, $1.count) }
        let columns = min(allColumns, Self.mostColumns)
        header = Array(first.prefix(columns))
        rows = read.rows.dropFirst().prefix(Self.mostCells / columns).map { Array($0.prefix(columns)) }
        allRows = text.cut ? nil : read.count - 1
    }

    // MARK: Reading

    /// What stands between the cells: what splits the most rows into the same number of them.
    static func separator(in text: String, more: Bool) -> UInt8? {
        let start = String(text.prefix(65_536))
        let more = more || start.utf8.count < text.utf8.count
        var best: (separator: UInt8, share: Double, columns: Int)?
        for separator in [UInt8(ascii: ","), UInt8(ascii: ";"), UInt8(ascii: "\t"), UInt8(ascii: "|")] {
            let read = parse(start, separator: separator, keep: 100)
            if read.open, !more { continue }
            var widths = read.rows.map(\.count)
            if more, read.count == widths.count, widths.count > 1 { widths.removeLast() }
            let split = widths.filter { $0 > 1 }
            // It splits fewer than half of the rows: sentences with commas in them, not a table.
            guard split.count * 2 >= widths.count,
                  let common = Dictionary(grouping: split, by: { $0 }).mapValues(\.count).max(by: { ($0.value, $0.key) < ($1.value, $1.key) })
            else { continue }
            let share = Double(common.value) / Double(widths.count)
            if best == nil || (share, common.key) > (best!.share, best!.columns) { best = (separator, share, common.key) }
        }
        return best?.separator
    }

    /// Cells may be in quotes, with separators, line breaks and doubled quotes inside. Empty lines are left out.
    /// - Returns: the first `keep` rows, how many there are in all, and whether a quote was still open at the end.
    static func parse(_ text: String, separator: UInt8, keep: Int) -> (rows: [[String]], count: Int, open: Bool) {
        var text = text
        return text.withUTF8 { bytes in
            let quote = UInt8(ascii: "\""), space = UInt8(ascii: " "), cr = UInt8(ascii: "\r"), lf = UInt8(ascii: "\n")
            var rows: [[String]] = []
            var row: [String] = []
            var cell: [UInt8] = []
            var count = 0, width = 0, open = false, i = 0
            let end = bytes.count
            while true {
                // One cell. Past `keep` they're only counted.
                let keeping = rows.count < keep
                var length = 0
                func add(_ byte: UInt8) {
                    length += 1
                    if keeping { cell.append(byte) }
                }
                cell.removeAll(keepingCapacity: true)
                var ahead = i
                while ahead < end, bytes[ahead] == space { ahead += 1 }
                if ahead < end, bytes[ahead] == quote {
                    i = ahead + 1
                    open = true
                    while i < end {
                        if bytes[i] != quote {
                            add(bytes[i])
                            i += 1
                        } else if i + 1 < end, bytes[i + 1] == quote {
                            add(quote)
                            i += 2
                        } else {
                            i += 1
                            open = false
                            break
                        }
                    }
                }
                while i < end, bytes[i] != separator, bytes[i] != cr, bytes[i] != lf {
                    add(bytes[i])
                    i += 1
                }
                if keeping { row.append(String(decoding: cell, as: UTF8.self)) }
                width += 1
                if i < end, bytes[i] == separator {
                    i += 1
                    continue
                }
                // The end of a row.
                if width > 1 || length > 0 {
                    count += 1
                    if keeping { rows.append(row) }
                }
                row.removeAll(keepingCapacity: true)
                width = 0
                if i < end { i += bytes[i] == cr && i + 1 < end && bytes[i + 1] == lf ? 2 : 1 }
                if i >= end { break }
            }
            return (rows, count, open)
        }
    }

    /// "1,250.50", "-3", "€ 12", "(40)", "85 %", "1e-5": not a date or a phone number with dashes.
    static func isNumber(_ cell: String) -> Bool {
        var digits = false
        var afterE = false
        for letter in cell.trimmingCharacters(in: .whitespaces) {
            switch letter {
            case "0"..."9":
                digits = true
                afterE = false
            case "+", "-", "−":
                if digits, !afterE { return false }
                afterE = false
            case "e", "E":
                guard digits, !afterE else { return false }
                afterE = true
            case ".", ",", "'", "’", " ", "\u{A0}", "\u{202F}", "%", "$", "€", "£", "¥", "(", ")":
                if afterE { return false }
            default:
                return false
            }
        }
        return digits && !afterE
    }

    /// Columns with only numbers in them (and gaps): they line up on the right.
    var numbers: [Bool] {
        let columns = max(header.count, rows.reduce(0) { max($0, $1.count) })
        return (0..<columns).map { column in
            var some = false
            for row in rows where column < row.count {
                if Self.isNumber(row[column]) {
                    some = true
                } else if !["", "-", "–", "—", "n/a", "null", "nan"].contains(row[column].trimmingCharacters(in: .whitespaces).lowercased()) {
                    return false
                }
            }
            return some
        }
    }

    // MARK: Showing

    /// "Showing the first 2,000 of 18,400 rows"; nil when all of it is shown.
    var partly: String? {
        var parts: [String] = []
        if allRows.map({ $0 > rows.count }) ?? true {
            parts.append("the first \(rows.count.formatted())" + (allRows.map { " of \($0.formatted())" } ?? "") + " rows")
        }
        if allColumns > Self.mostColumns { parts.append("\(Self.mostColumns) of \(allColumns.formatted()) columns") }
        return parts.isEmpty ? nil : "Showing " + parts.joined(separator: " and ")
    }

    var html: String {
        let numbers = numbers
        var body = "<div class=\"sheet\"><table><thead><tr>"
        for column in numbers.indices {
            body += "<th scope=\"col\"\(numbers[column] ? " class=\"n\"" : "")>\(column < header.count ? Self.shown(header[column]) : "")</th>"
        }
        body += "</tr></thead><tbody>"
        for row in rows {
            body += "<tr>"
            for column in numbers.indices {
                body += numbers[column] ? "<td class=\"n\">" : "<td>"
                if column < row.count { body += Self.shown(row[column]) }
                body += "</td>"
            }
            body += "</tr>"
        }
        return ArtifactRendering.page(body: body + "</tbody></table></div>", extraStyle: Self.style)
    }

    private static func shown(_ cell: String) -> String {
        let part = cell.utf8.count > mostLetters && cell.count > mostLetters ? cell.prefix(mostLetters) + "…" : cell[...]
        let special: Set<UInt8> = [UInt8(ascii: "&"), UInt8(ascii: "<"), UInt8(ascii: ">"), UInt8(ascii: "\"")]
        return part.utf8.contains(where: special.contains) ? ArtifactRendering.escape(String(part)) : String(part)
    }

    /// The table scrolls both ways in its own box, so the header can stay at its top.
    static let style = """
    body { padding: 0; }
    .sheet { --cell: #ffffff; --head: #e9e9ee; position: fixed; inset: 0; overflow: auto; }
    .sheet table { display: table; overflow: visible; margin: 0 0 24px; border-collapse: separate; border-spacing: 0;
                   width: max-content; min-width: 100%; font: -apple-system-subheadline; line-height: 1.35;
                   font-family: -apple-system, system-ui, sans-serif; }
    .sheet th, .sheet td { border: none; border-bottom: 1px solid rgba(127,127,127,0.25); border-right: 1px solid rgba(127,127,127,0.18);
                           padding: 9px 12px; vertical-align: top; text-align: left; background: var(--cell);
                           max-width: min(22em, 80vw); white-space: pre-line; overflow-wrap: break-word; }
    .sheet th { position: sticky; top: 0; z-index: 1; background: var(--head); font-weight: 600; vertical-align: bottom; }
    .sheet .n { text-align: right; font-variant-numeric: tabular-nums; }
    .sheet td.n { white-space: nowrap; }
    @media (prefers-color-scheme: dark) { .sheet { --cell: #182025; --head: #26323a; } }
    """
}
