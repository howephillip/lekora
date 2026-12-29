import SwiftUI
import CryptoKit

// Text, code, documents, web pages, drawings and diagrams in the file viewer: laid out like artifacts, read-only
// (docs/file-viewer.md).

/// A file's text, however its machine wrote it.
struct FileText: Equatable, Sendable {
    let text: String
    /// Only its first part: the rest is too much to lay out on a phone.
    var cut = false

    /// The most characters laid out as lines.
    static let limit = 2_000_000
    /// The biggest page that runs whole (half a web page is no web page).
    static let pageLimit = 30_000_000

    enum Problem: LocalizedError, Equatable {
        case tooBig, notText

        var errorDescription: String? {
            switch self {
            case .tooBig: "This page is too big to show on an iPhone. You can share it to open it on a computer."
            case .notText: "This file is damaged: it should be text, but it isn't."
            }
        }
    }

    /// Web pages, drawings and diagrams are read whole, tables as far as their rows are counted; everything else up to
    /// `limit`.
    static func read(_ url: URL, kind: String) throws -> FileText {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        try handle.seek(toOffset: 0)
        return try read(size: Int(size), kind: kind) { try handle.read(upToCount: $0) ?? Data() }
    }

    /// The same for a file that is only in memory (Private's).
    static func read(_ data: Data, kind: String) throws -> FileText {
        try read(size: data.count, kind: kind) { Data(data.prefix($0)) }
    }

    private static func read(size: Int, kind: String, start: (Int) throws -> Data) throws -> FileText {
        let whole = ["html", "svg", "mermaid"].contains(kind)
        if whole, size > pageLimit { throw Problem.tooBig }
        let table = kind == "table"
        let data = try start(whole || table ? pageLimit : limit * 4)  // a character is at most 4 bytes, nearly always
        guard let text = decode(data, more: size > data.count, anyway: true) else { throw Problem.notText }
        if whole { return FileText(text: text) }
        var first = table ? FileText(text: text) : FileText(text: text).firstPart()
        if size > data.count { first.cut = true }
        return first
    }

    /// At most `limit` characters, to the end of a line.
    func firstPart(_ limit: Int = FileText.limit) -> FileText {
        guard text.utf8.count > limit,
              let end = text.index(text.startIndex, offsetBy: limit, limitedBy: text.endIndex), end < text.endIndex else { return self }
        let part = text[..<end]
        let line = part.suffix(10_000).lastIndex(where: \.isNewline)
        return FileText(text: String(line.map { part[..<$0] } ?? part), cut: true)
    }

    /// nil: it isn't text. UTF-8, UTF-16 when it's marked as such, else, for a file whose name says it's text
    /// (`anyway`), the old Western letters. Without `anyway` a control character is enough to say no.
    static func decode(_ data: Data, more: Bool = false, anyway: Bool) -> String? {
        let mark = [UInt8](data.prefix(3))
        if mark.starts(with: [0xFF, 0xFE]) || mark.starts(with: [0xFE, 0xFF]) {
            let little = mark[0] == 0xFF
            let bytes = [UInt8](data.dropFirst(2))
            let units = stride(from: 0, to: bytes.count - 1, by: 2).map {
                little ? UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8 : UInt16(bytes[$0]) << 8 | UInt16(bytes[$0 + 1])
            }
            guard !units.contains(where: { $0 < 32 && refused(UInt8($0), anyway: anyway) }) else { return nil }
            return String(decoding: units, as: UTF16.self)
        }
        let body = mark == [0xEF, 0xBB, 0xBF] ? data.dropFirst(3) : data
        guard !body.contains(where: { refused($0, anyway: anyway) }) else { return nil }
        if let text = String(data: body, encoding: .utf8) { return text }
        if more {
            // Cut in the middle of a letter.
            for missing in 1...3 {
                if let text = String(data: body.dropLast(missing), encoding: .utf8) { return text }
            }
        }
        return anyway ? String(data: body, encoding: .windowsCP1252) ?? String(data: body, encoding: .isoLatin1) : nil
    }

    /// Text has tabs and line ends, and no other control characters. In a file that says it's text only an empty
    /// byte counts: logs carry colour codes.
    private static func refused(_ byte: UInt8, anyway: Bool) -> Bool {
        if anyway { return byte == 0 }
        return byte < 32 ? ![9, 10, 12, 13].contains(byte) : byte == 127
    }
}

/// What a page is made of and what can be changed about it.
enum FilePage {
    /// What "…" offers; nothing: no menu.
    struct Options: Equatable {
        var source = false
        var wrap = false
        var size = false
    }

    /// Shown as lines of text (code, text, or a page's source).
    static func showsLines(kind: String, source: Bool) -> Bool { ArtifactRendering.commentable(kind: kind, source: source) }

    static func options(kind: String, source: Bool) -> Options {
        let lines = showsLines(kind: kind, source: source)
        return Options(source: !["code", "text"].contains(kind), wrap: lines && kind != "text", size: lines)
    }

    /// Colouring every word of a very long file takes seconds and helps nobody: from here on it's plain.
    static let coloured = 400_000

    /// A page to draw.
    struct Made: Equatable, Sendable {
        let html: String
        /// Over it, when it isn't all there: what's shown, and what to do.
        var partly: String?
        var advice = ""
    }

    /// - Parameter size: the whole file's.
    static func make(_ text: FileText, size: Int, kind: String, language: String?, source: Bool, wrap: Bool, codeSize: Int) -> Made {
        var (kind, language, source) = (kind, language, source)
        if kind == "table" {
            if !source, let table = FileTable(text) {
                return Made(html: table.html, partly: table.partly, advice: "Share the file to see them all.")
            }
            // Its own text, or not a table after all.
            (kind, language, source) = (source ? "code" : "text", "text", false)
        }
        let part = showsLines(kind: kind, source: source) ? text.firstPart() : text
        return Made(html: html(part, kind: kind, language: language, source: source, wrap: wrap, codeSize: codeSize),
                    partly: part.cut ? "This is the first part" : nil,
                    advice: "The whole file is \(FileWords.size(size)), too much for one page. Share it to read all of it.")
    }

    /// Headings hardly bigger than the text once that's very large, as iOS does: a few words filled the screen. And no
    /// gap above the first.
    static let documentStyle = """
    h1, h2, h3, h4, h5, h6 { margin: min(1.2em, 30px) 0 min(0.5em, 14px); }
    h1 { font-size: min(1.6em, max(1.1em, 40px)); }
    h2 { font-size: min(1.35em, max(1.06em, 34px)); }
    h3 { font-size: min(1.15em, max(1.03em, 29px)); }
    body > :first-child { margin-top: 0; }
    """

    static func html(_ text: FileText, kind: String, language: String?, source: Bool, wrap: Bool, codeSize: Int) -> String {
        if kind == "markdown", !source {
            return ArtifactRendering.page(body: Markdown.html(text.text), extraStyle: ArtifactRendering.tokenStyle + documentStyle)
        }
        guard showsLines(kind: kind, source: source), text.text.utf8.count > coloured else {
            return ArtifactRendering.html(kind: kind, content: text.text, language: language, wrap: wrap, codeSize: codeSize, source: source)
        }
        return ArtifactRendering.html(kind: "code", content: text.text, language: "text", wrap: wrap || kind == "text", codeSize: codeSize)
    }

    /// Each file's page gets an address of its own, so it can't read what another one keeps. File ids can hold
    /// what an address can't.
    static func home(_ id: String) -> String {
        "file-" + SHA256.hash(data: Data(id.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Wrapping and text size, changed on the page that's there: it keeps its place.
    static func look(wrap: Bool, codeSize: Int) -> String {
        "document.body.classList.toggle('wrap', \(wrap)); " +
            "document.documentElement.style.setProperty('--code-size', '\(min(max(codeSize, 9), 24))px');"
    }
}

#if os(iOS)
/// A page in the sealed web view artifacts use. Nothing to comment on, and nothing it keeps is saved.
struct FilePageView: View {
    let file: FileToView
    let url: URL
    let kind: String
    let language: String?
    /// Its own text instead of the page.
    let source: Bool

    @StateObject private var web = ArtifactWebController(reportsErrors: true)
    @State private var text: FileText?
    /// What's on screen: is it all of the file?
    @State private var page: FilePage.Made?
    @State private var failure: String?
    /// The page was handed over to be drawn.
    @State private var made = false
    /// `source` as it was then: coming back from another screen doesn't lay it out again, and it keeps its place.
    @State private var madeSource: Bool?
    /// It's taking long enough for a spinner.
    @State private var slow = false
    @AppStorage("artifactWrapLines") private var wrapLines = false
    @AppStorage("artifactCodeSize") private var codeSize = 13

    private var showsLines: Bool { FilePage.showsLines(kind: kind, source: source) }
    private var drawn: Bool { made && !web.loading }

    var body: some View {
        ZStack {
            ArtifactWebView(controller: web)
                .opacity(drawn ? 1 : 0)
                .animation(.easeOut(duration: 0.2), value: drawn)
            if let failure {
                LKPage { LKEmpty("Couldn't Open It", failure, symbol: "exclamationmark.triangle", tint: LK.Palette.warning) }
            } else if let text, text.text.allSatisfy(\.isWhitespace) {
                LKPage { LKEmpty("Nothing in It", "This file has no text in it.", symbol: "doc") }
            } else if !drawn, slow {
                ProgressView()
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) { notes }
        .task(id: source) { await show() }
        .task {
            try? await Task.sleep(for: .milliseconds(300))
            slow = true
        }
        .onChange(of: wrapLines) { restyle() }
        .onChange(of: codeSize) { restyle() }
        .onChange(of: web.loads) { restyle() }  // changed while it was being laid out
    }

    /// Over the page: it's only the first part, or it hit an error (then it may be blank).
    @ViewBuilder
    private var notes: some View {
        if failure == nil, drawn {
            if let page, let partly = page.partly {
                note(partly, page.advice)
            } else if !showsLines, let error = web.pageError {
                note("This \(ArtifactRendering.kindName(kind).lowercased()) hit an error", error, isProblem: true)
            }
        }
    }

    private func note(_ title: String, _ words: String, isProblem: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: isProblem ? "exclamationmark.triangle.fill" : "text.page")
                .font(LK.Typography.subheadline.weight(.semibold))
            Text(words)
                .font(isProblem ? .system(.caption, design: .monospaced) : LK.Typography.caption)
                .lineLimit(isProblem ? 3 : nil)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .lkSoftCard(padding: 12, tint: isProblem ? LK.Palette.warning : nil)
        .padding(.horizontal, LK.Spacing.md)
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }

    private func show() async {
        guard madeSource != source else { return }
        made = false
        madeSource = nil
        do {
            let (url, kind, language, source, wrap, codeSize, known) = (url, kind, language, source, wrapLines, codeSize, text)
            let size = file.size
            let (read, page) = try await Task.detached(priority: .userInitiated) {
                let read = try known ?? FileText.read(url, kind: kind)
                return (read, FilePage.make(read, size: size, kind: kind, language: language, source: source, wrap: wrap, codeSize: codeSize))
            }.value
            guard !Task.isCancelled else { return }
            text = read
            self.page = page
            let runsItself = kind == "html" && !source
            // A page that names no background counts on white, and drawings are made for paper: on the app's dark
            // page their black would be lost.
            web.webView.isOpaque = runsItself || (kind == "svg" && !source)
            web.webView.overrideUserInterfaceStyle = kind == "svg" && !source ? .light : .unspecified
            web.show(page.html, artifactId: FilePage.home(file.id))
            made = true
            madeSource = source
        } catch {
            guard !Task.isCancelled else { return }
            failure = error.localizedDescription
        }
    }

    private func restyle() {
        guard drawn, showsLines, !(text.map(\.text.isEmpty) ?? true) else { return }
        web.run(FilePage.look(wrap: wrapLines || kind == "text", codeSize: codeSize))
    }
}
#endif
