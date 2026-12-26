import XCTest
@testable import Lekora

/// Which viewer opens a file, what it's called, and what opening and closing do (docs/file-viewer.md).
final class FileViewerTests: XCTestCase {
    private let generic = "application/octet-stream"
    private let text = FileOpening.page(kind: "text", language: nil)

    private func opening(_ name: String, _ mime: String = "application/octet-stream") -> FileOpening {
        FileOpening.of(name: name, mime: mime)
    }

    private func language(_ name: String) -> String? {
        guard case .page("code", let language) = opening(name) else { return nil }
        return language
    }

    // MARK: Who opens it

    func testTheIPhoneKeepsWhatItShowsWell() {
        for name in ["a.jpg", "a.JPEG", "a.png", "a.heic", "a.gif", "a.webp", "a.pdf", "a.docx", "a.doc", "a.xlsx", "a.pptx", "a.pages",
                     "a.numbers", "a.key", "a.rtf", "a.mp4", "a.mov", "a.mp3", "a.m4a", "a.wav", "a.usdz", "a.reality"] {
            XCTAssertEqual(opening(name), .iPhone, name)
        }
    }

    func testModels() {
        for ending in ModelReader.extensions {
            XCTAssertEqual(opening("part.\(ending)"), .model, ending)
            XCTAssertEqual(opening("PART.\(ending.uppercased())"), .model, ending)
        }
    }

    func testTheEndingWinsOverTheType() {
        XCTAssertEqual(opening("bottle.stl", "application/vnd.ms-pki.stl"), .model)
        XCTAssertEqual(opening("bottle.stl", "text/plain"), .model)
        XCTAssertEqual(opening("app.ts", "video/mp2t"), .page(kind: "code", language: "typescript"))
        XCTAssertEqual(opening("part.step", "text/plain"), FileOpening.none)
        XCTAssertEqual(opening("notes.md", "application/pdf"), .page(kind: "markdown", language: nil))
    }

    func testTheTypeHelpsWhenTheEndingIsUnknown() {
        XCTAssertEqual(opening("bottle", "model/stl"), .model)
        XCTAssertEqual(opening("bottle", "application/vnd.ms-pki.stl"), .model)
        XCTAssertEqual(opening("photo", "image/png"), .iPhone)
        XCTAssertEqual(opening("report.v2", "application/pdf"), .iPhone)
        XCTAssertEqual(opening("page", "text/html; charset=utf-8"), .page(kind: "html", language: nil))
        XCTAssertEqual(opening("drawing", "image/svg+xml"), .page(kind: "svg", language: nil))
        XCTAssertEqual(opening("notes.xyz", "text/plain"), text)
        XCTAssertEqual(opening("notes.xyz", "text/x-something"), text)
        XCTAssertEqual(opening("data.xyz", "application/octet-stream"), FileOpening.none)
        XCTAssertEqual(opening("data", ""), FileOpening.none)
        XCTAssertEqual(opening("", ""), FileOpening.none)
        // The iPhone and the model reader go by the ending: it's given the right one.
        XCTAssertEqual(FileKind.fullName("bottle", mime: "model/stl"), "bottle.stl")
        XCTAssertEqual(FileKind.fullName("photo", mime: "image/png"), "photo.png")
        XCTAssertEqual(FileKind.fullName("bottle.stl", mime: "model/obj"), "bottle.stl")
        XCTAssertEqual(FileKind.fullName("data.xyz", mime: generic), "data.xyz")
    }

    func testPages() {
        XCTAssertEqual(opening("index.html"), .page(kind: "html", language: nil))
        XCTAssertEqual(opening("README.md"), .page(kind: "markdown", language: nil))
        XCTAssertEqual(opening("logo.svg"), .page(kind: "svg", language: nil))
        XCTAssertEqual(opening("flow.mmd"), .page(kind: "mermaid", language: nil))
        XCTAssertEqual(opening("notes.txt"), text)
        XCTAssertEqual(opening("worker.log"), text)
        for (name, expected) in ["a.py": "python", "a.swift": "swift", "a.jsx": "javascript", "a.tsx": "typescript", "a.sh": "bash",
                                 "a.json": "json", "a.yml": "yaml", "a.toml": "toml", "a.cpp": "cpp", "a.h": "c", "a.rs": "rust",
                                 "a.sql": "sql", "a.xml": "xml", "a.patch": "diff", "Dockerfile": "dockerfile", "Dockerfile.dev": "dockerfile",
                                 "Makefile": "makefile", "bottle.gcode": "text"] {
            XCTAssertEqual(language(name), expected, name)
        }
        XCTAssertNotNil(language("bottle.scad"))
    }

    func testNobodyShowsThese() {
        for name in ["a.step", "a.STP", "a.iges", "a.sldprt", "a.dwg", "a.fbx", "a.zip", "a.tar.gz", "a.7z", "a.ttf", "a.woff2", "a.exe"] {
            XCTAssertEqual(opening(name), FileOpening.none, name)
            XCTAssertFalse(FileKind.of(name: name, mime: generic).unsure, "\(name) isn't fetched just to say so")
        }
    }

    // MARK: Words

    func testWords() {
        let words = ["bottle.stl": "3D model", "a.usdz": "3D model", "a.jpg": "Photo", "a.pdf": "PDF", "a.docx": "Word document",
                     "a.csv": "Spreadsheet", "a.xlsx": "Spreadsheet", "a.pptx": "Presentation", "a.html": "Web page", "a.md": "Document",
                     "a.py": "Python code", "a.cpp": "C++ code", "a.js": "JavaScript code", "a.sh": "Shell script", "a.json": "JSON data",
                     "a.txt": "Text", "a.log": "Log", "a.step": "CAD file (STEP)", "a.stp": "CAD file (STEP)", "a.igs": "CAD file (IGES)",
                     "a.dwg": "CAD drawing (DWG)", "a.zip": "Zip archive", "a.tar.gz": "Archive (GZ)", "a.mkv": "Video", "a.mp3": "Audio",
                     "Dockerfile": "Dockerfile", "a.xyz": "File", "": "File"]
        for (name, expected) in words { XCTAssertEqual(FileWords.kind(name: name, mime: generic), expected, name) }
        XCTAssertEqual(FileWords.kind(name: "bottle", mime: "model/stl"), "3D model")
        XCTAssertEqual(FileWords.kind(name: "notes.xyz", mime: "text/plain"), "Text")
    }

    func testWhatToAskFor() {
        func sentence(_ name: String) -> String { FileWords.cannotShow(FileKind.of(name: name, mime: generic)) }
        XCTAssertEqual(sentence("a.step"), "Your iPhone and Lekora can't show this kind of file. Ask your agent for an STL or 3MF copy to see it here.")
        XCTAssertTrue(sentence("a.zip").hasSuffix("Ask your agent for the files inside it to see them here."))
        XCTAssertTrue(sentence("a.mkv").hasSuffix("Ask your agent for an MP4 copy to play it here."))
        XCTAssertTrue(sentence("a.exe").contains("Share it"))
        XCTAssertTrue(sentence("a.xyz").contains("a PDF copy"))
    }

    func testFetching() {
        XCTAssertEqual(FileWords.fetching(12_000_000), "Fetching 12 MB…")
        XCTAssertEqual(FileWords.fetching(0), "Fetching…")
    }

    // MARK: What the content says

    private func settled(_ name: String, _ content: Data, more: Bool = false, previews: Bool = false) -> FileOpening {
        FileKind.of(name: name, mime: generic).settled(start: content, more: more, previews: { previews })
    }

    func testAnUnknownFileIsReadFirst() {
        XCTAssertEqual(settled("LICENSE", Data("Free for all — ünïcode\r\n\tyes\n".utf8)), text)
        XCTAssertEqual(settled("LICENSE", Data("hello".utf8), previews: true), text, "text comes before the iPhone's preview")
        XCTAssertEqual(settled("blob.xyz", Data([1, 2, 3, 0])), FileOpening.none)
        XCTAssertEqual(settled("blob.xyz", Data([0x89, 0x50, 0x4E, 0x47, 0, 0]), previews: true), .iPhone)
        XCTAssertEqual(settled("old.xyz", Data([0x63, 0x61, 0x66, 0xE9])), FileOpening.none, "not UTF-8")
        XCTAssertEqual(settled("colour.xyz", Data("\u{1B}[31mred".utf8)), FileOpening.none, "a control character")
        // Cut in the middle of "é", with more to come.
        XCTAssertEqual(settled("long.xyz", Data("caf\u{E9}".utf8).dropLast(), more: true), text)
        XCTAssertEqual(settled("long.xyz", Data("caf\u{E9}".utf8).dropLast()), FileOpening.none)
    }

    func testAWrongEndingNeverEndsInABlankScreen() {
        let binary = Data([0x47, 0x40, 0, 0x10, 0])
        XCTAssertEqual(settled("clip.ts", binary, previews: true), .iPhone, "a video, not TypeScript")
        XCTAssertEqual(settled("clip.ts", Data("let a = 1".utf8), previews: true), .page(kind: "code", language: "typescript"))
        XCTAssertEqual(settled("tool.py", binary, previews: true), FileOpening.none, "the iPhone says yes to any .py")
        XCTAssertEqual(settled("server.key", Data("-----BEGIN PRIVATE KEY-----\n".utf8), previews: true), text)
        XCTAssertEqual(settled("talk.key", Data([0x50, 0x4B, 3, 4, 0, 0]), previews: true), .iPhone)
        XCTAssertEqual(settled("photo.jpg", Data([0xFF, 0xD8, 0]), previews: true), .iPhone)
        XCTAssertEqual(settled("photo.jpg", binary), FileOpening.none)
        XCTAssertEqual(settled("part.step", Data("ISO-10303-21;".utf8), previews: true), FileOpening.none)
        XCTAssertEqual(settled("part.stl", Data("solid".utf8)), .model)
    }

    /// The iPhone says it can show anything called report.pdf, and shows a blank page when it isn't one.
    func testReadableTextUnderAnotherEndingIsShownAsText() {
        let web = FileOpening.page(kind: "html", language: nil)
        for name in ["report.pdf", "brief.docx", "old.doc", "table.xlsx", "talk.pptx", "notes.pages", "photo.png", "clip.mp4", "song.mp3"] {
            XCTAssertEqual(settled(name, Data("# Notes\n\nHello".utf8), previews: true), text, name)
            XCTAssertEqual(settled(name, Data("\n <!DOCTYPE HTML><html><body>404</body></html>".utf8), previews: true), web, name)
            XCTAssertEqual(settled(name, Data([0x50, 0x4B, 3, 4, 0, 0]), previews: true), .iPhone, name)
        }
        XCTAssertEqual(settled("report.pdf", Data("<html><h1>Not found</h1></html>".utf8), previews: true), web)
        XCTAssertEqual(settled("report.pdf", Data("<?xml version=\"1.0\"?>\n<html xmlns=\"x\">".utf8), previews: true), web)
        XCTAssertEqual(settled("report.pdf", Data("<?xml version=\"1.0\"?><error/>".utf8), previews: true), text)
        // Real ones that happen to be all readable letters.
        XCTAssertEqual(settled("report.pdf", Data("%PDF-1.4\n1 0 obj".utf8), previews: true), .iPhone)
        XCTAssertEqual(settled("letter.doc", Data("{\\rtf1 Hello}".utf8), previews: true), .iPhone)
        XCTAssertEqual(settled("letter.rtf", Data("{\\rtf1 Hello}".utf8), previews: true), .iPhone)
    }

    // MARK: Tables

    func testCSVOpensAsATable() {
        let table = FileOpening.page(kind: "table", language: nil)
        XCTAssertEqual(opening("times.csv"), table)
        XCTAssertEqual(opening("times.TSV"), table)
        XCTAssertEqual(opening("times", "text/csv"), table)
        XCTAssertEqual(opening("times", "text/tab-separated-values"), table)
        XCTAssertEqual(settled("times.csv", Data("Part,Minutes\nBottle,250\nCap,35\n".utf8), previews: true), table)
        XCTAssertEqual(settled("times.csv", Data([0x4E, 0x3B, 0x4F, 0x0A, 0xE9, 0x3B, 0x31]), previews: true), table, "old Western letters")
        // Not a table: text, or the error page it really is.
        XCTAssertEqual(settled("times.csv", Data("Just a note\nwith two lines".utf8), previews: true), text)
        XCTAssertEqual(settled("times.csv", Data("<!doctype html><p>a, b".utf8), previews: true), .page(kind: "html", language: nil))
        XCTAssertEqual(settled("times.csv", Data([0x50, 0x4B, 3, 4, 0]), previews: true), FileOpening.none)
        XCTAssertEqual(FilePage.options(kind: "table", source: false), .init(source: true, wrap: false, size: false), "its text is in the menu")
        XCTAssertEqual(FilePage.options(kind: "table", source: true), .init(source: true, wrap: true, size: true))
    }

    private func table(_ text: String, cut: Bool = false) -> FileTable? { FileTable(FileText(text: text, cut: cut)) }

    func testReadingCells() throws {
        let read = try XCTUnwrap(table("Name,Note,\"Size, mm\"\r\n\"Bottle\",\"5\"\" wide,\r\ntwo lines\",54\r\n\r\nCap, \"a, b\",\r\n"))
        XCTAssertEqual(read.header, ["Name", "Note", "Size, mm"])
        XCTAssertEqual(read.rows, [["Bottle", "5\" wide,\r\ntwo lines", "54"], ["Cap", "a, b", ""]])
        XCTAssertEqual(read.allRows, 2)
        XCTAssertNil(read.partly)
        // Its mark at the start isn't part of the first name.
        let marked = try XCTUnwrap(FileText.decode(Data([0xEF, 0xBB, 0xBF]) + Data("a,b\n1,2".utf8), anyway: true))
        XCTAssertEqual(table(marked)?.header, ["a", "b"])
        XCTAssertEqual(table("a,b\r1,2\r")?.rows, [["1", "2"]], "line ends of old Macs")
        XCTAssertEqual(table("Größe,b\n👋,2")?.rows, [["👋", "2"]])
        XCTAssertEqual(table("a,b,c\n1\n1,2,3,4")?.numbers.count, 4, "rows of different lengths")
    }

    func testFindingTheSeparator() {
        func found(_ text: String) -> Character? { FileTable.separator(in: text, more: false).map { Character(UnicodeScalar($0)) } }
        XCTAssertEqual(found("a,b\n1,2"), ",")
        XCTAssertEqual(found("Teil;Preis\nFlasche;1,50\nDeckel;0,75"), ";", "a comma in every price")
        XCTAssertEqual(found("a\tb, c\n1\t2"), "\t")
        XCTAssertEqual(found("a|b\n1|2"), "|")
        XCTAssertEqual(found("a,b\n\"x;y;z\",2\n\"x;y;z\",3"), ",")
        XCTAssertNil(found("one column\nonly"))
        XCTAssertNil(found(""))
        XCTAssertNil(found("Dear all,\nno table here\nnor here\nnor there"))
    }

    func testAQuoteThatNeverClosesIsShownAsText() {
        let broken = "a,b\n1,2\n3,4\n\"5,6\n7,8"
        XCTAssertNil(table(broken))
        let page = FilePage.make(FileText(text: broken), size: 20, kind: "table", language: nil, source: false, wrap: false, codeSize: 13)
        XCTAssertTrue(page.html.contains("data-line=\"5\""))
        XCTAssertNil(page.partly)
    }

    func testALongTableShowsItsFirstRows() throws {
        func rows(_ count: Int) -> String { "n,name\n" + (1...count).map { "\($0),row \($0)\n" }.joined() }
        let long = try XCTUnwrap(table(rows(18_400)))
        XCTAssertEqual(long.rows.count, 2_000)
        XCTAssertEqual(long.rows.last, ["2000", "row 2000"])
        XCTAssertEqual(long.partly, "Showing the first \(2_000.formatted()) of \(18_400.formatted()) rows")
        XCTAssertNil(try XCTUnwrap(table(rows(2_000))).partly)
        // Too long a file to count: no number we don't know, and no half row at the end.
        XCTAssertEqual(table(rows(3_000), cut: true)?.partly, "Showing the first \(2_000.formatted()) rows")
        XCTAssertEqual(table("a,b\n1,2\n3,\"4", cut: true)?.rows, [["1", "2"]])
        let wide = (0..<500).map { "c\($0)" }.joined(separator: ",")
        let read = try XCTUnwrap(table(wide + "\n" + wide))
        XCTAssertEqual(read.header.count, 200)
        XCTAssertEqual(read.partly, "Showing 200 of 500 columns")
        let page = FilePage.make(FileText(text: rows(18_400)), size: 300_000, kind: "table", language: nil, source: false, wrap: false, codeSize: 13)
        XCTAssertEqual(page.partly, long.partly)
        XCTAssertEqual(page.advice, "Share the file to see them all.")
    }

    func testNumbersLineUpOnTheRight() throws {
        for number in ["1", "-3", "+4", "1,250.50", "1.250,50", "1 250", "€ 12", "$1.50", "(40)", "85 %", "1e-5", "2.5E+3", ".5", "−2"] {
            XCTAssertTrue(FileTable.isNumber(number), number)
        }
        for other in ["", "abc", "2026-12-25", "555-1234", "1e", "e5", "3 mm", "v1", "-", "12:30", "1-2"] {
            XCTAssertFalse(FileTable.isNumber(other), other)
        }
        let read = try XCTUnwrap(table("Part,2025,Date,Note\nBottle,250,2026-12-25,\nCap,n/a,2026-12-26,\nRing,,2026-12-27,"))
        XCTAssertEqual(read.numbers, [false, true, false, false], "gaps don't matter; an empty column isn't numbers")
        XCTAssertTrue(read.html.contains("<th scope=\"col\" class=\"n\">2025</th>"))
        XCTAssertTrue(read.html.contains("<td class=\"n\">250</td>"))
        XCTAssertTrue(read.html.contains("<td>Bottle</td>"))
    }

    func testCellsAreDataNotHTML() throws {
        let page = try XCTUnwrap(table("<b>a</b>,b\n<script>alert(1)</script>,\"\"\"x\"\" & y\"")).html
        XCTAssertFalse(page.contains("<script"))
        XCTAssertFalse(page.contains("<b>a"))
        XCTAssertTrue(page.contains("&lt;script&gt;alert(1)&lt;/script&gt;"))
        XCTAssertTrue(page.contains("&quot;x&quot; &amp; y"))
        let long = try XCTUnwrap(table("a,b\n\(String(repeating: "x", count: 5_000)),1")).html
        XCTAssertTrue(long.contains(String(repeating: "x", count: 2_000) + "…"))
        XCTAssertFalse(long.contains(String(repeating: "x", count: 2_001)))
    }

    func testATablesOwnText() {
        let page = FilePage.make(FileText(text: "a,b\n1,2 // x"), size: 9, kind: "table", language: nil, source: true, wrap: false, codeSize: 13)
        XCTAssertTrue(page.html.contains("1,2 // x"), "plain, no colours")
        XCTAssertFalse(page.html.contains("class=\"sheet\""))
    }

    /// At the largest text size a few words of a heading filled the screen.
    func testHeadingsStopGrowing() {
        let page = FilePage.html(FileText(text: "# Title\n\nText"), kind: "markdown", language: nil, source: false, wrap: false, codeSize: 13)
        XCTAssertTrue(page.contains("h1 { font-size: min(1.6em, max(1.1em, 40px)); }"))
        XCTAssertTrue(page.contains("body > :first-child { margin-top: 0; }"))
        XCTAssertTrue(page.contains("<h1>Title</h1>"))
    }

    func testADotFileIsADiagramsTextOrAWordTemplate() {
        XCTAssertEqual(opening("graph.dot", "application/msword"), FileOpening.none, "looked at first")
        XCTAssertEqual(FileWords.kind(name: "graph.dot", mime: "application/msword"), "File")
        XCTAssertEqual(settled("graph.dot", Data("digraph { a -> b }".utf8), previews: true), text)
        XCTAssertEqual(settled("letter.dot", Data([0xD0, 0xCF, 0x11, 0xE0, 0]), previews: true), .iPhone)
    }

    /// The title says what's on screen, not what the name promised.
    @MainActor
    func testTheTitleFitsWhatIsShown() async throws {
        func words(_ name: String, _ content: Data, previews: Bool = true) async throws -> String {
            let url = folder.appendingPathComponent(name)
            try content.write(to: url)
            return try await FileReady.look(at: url, as: file(name), previews: { _ in previews }).words
        }
        let binary = Data([0x47, 0x40, 0, 0x10, 0])
        let cases: [(String, Data, Bool, String)] = [
            ("clip.ts", binary, true, "Video"), ("app.ts", Data("let a = 1".utf8), true, "TypeScript code"),
            ("server.key", Data("-----BEGIN PRIVATE KEY-----".utf8), true, "Text"), ("talk.key", binary, true, "Presentation"),
            ("report.pdf", Data("<html></html>".utf8), true, "Web page"), ("brief.docx", Data("# Hi".utf8), true, "Text"),
            ("graph.dot", Data("digraph {}".utf8), true, "Text"), ("letter.dot", binary, true, "Word document"),
            ("tool.py", binary, true, "File"), ("photo.jpg", binary, false, "Photo"), ("film.mkv", binary, true, "Video"),
            ("a.md", Data("# Hi".utf8), true, "Document"), ("NOTES", Data("hi".utf8), true, "Text"),
        ]
        for (name, content, previews, expected) in cases {
            let got = try await words(name, content, previews: previews)
            XCTAssertEqual(got, expected, name)
        }
    }

    // MARK: Text

    func testLetters() {
        XCTAssertEqual(FileText.decode(Data("Grüße 👋".utf8), anyway: false), "Grüße 👋")
        XCTAssertEqual(FileText.decode(Data([0xEF, 0xBB, 0xBF]) + Data("hi".utf8), anyway: false), "hi", "without its mark")
        XCTAssertEqual(FileText.decode(Data([0xFF, 0xFE]) + "é👋".data(using: .utf16LittleEndian)!, anyway: false), "é👋")
        XCTAssertEqual(FileText.decode(Data([0xFE, 0xFF]) + "é👋".data(using: .utf16BigEndian)!, anyway: false), "é👋")
        XCTAssertEqual(FileText.decode(Data([0xFF, 0xFE, 0x41]), anyway: false), "", "half a letter")
        XCTAssertEqual(FileText.decode(Data([0x63, 0x61, 0x66, 0xE9]), anyway: true), "café", "old Western letters")
        XCTAssertNil(FileText.decode(Data([0x63, 0x61, 0x66, 0xE9]), anyway: false))
        XCTAssertNil(FileText.decode(Data([0x41, 0, 0x42]), anyway: true))
        XCTAssertEqual(FileText.decode(Data(), anyway: false), "")
        // A cut-off file inside data that doesn't start at 0 (a slice).
        XCTAssertEqual(FileText.decode(Data("xxhello".utf8).dropFirst(2), anyway: false), "hello")
    }

    func testOnlyTheFirstPartOfALongText() {
        let long = FileText(text: String(repeating: "0123456789\n", count: 10))
        let part = long.firstPart(25)
        XCTAssertTrue(part.cut)
        XCTAssertEqual(part.text, "0123456789\n0123456789", "whole lines")
        XCTAssertEqual(FileText(text: String(repeating: "x", count: 30)).firstPart(25).text.count, 25)
        XCTAssertEqual(FileText(text: "short").firstPart(25), FileText(text: "short"))
        XCTAssertFalse(FileText(text: String(repeating: "é", count: 20)).firstPart(25).cut, "counts letters, not bytes")
    }

    func testReading() throws {
        let line = String(repeating: "a", count: 99) + "\n"
        let long = try write(String(repeating: line, count: 25_000), "long.log")
        let read = try FileText.read(long, kind: "text")
        XCTAssertTrue(read.cut)
        XCTAssertEqual(read.text.count, 1_999_999)
        XCTAssertFalse(try FileText.read(long, kind: "html").cut, "half a web page is no web page")
        XCTAssertFalse(try FileText.read(long, kind: "table").cut, "all its rows are counted")
        XCTAssertEqual(try FileText.read(try write("hi", "a.txt"), kind: "text"), FileText(text: "hi"))
        XCTAssertEqual(try FileText.read(try write("", "b.txt"), kind: "text"), FileText(text: ""))
        XCTAssertThrowsError(try FileText.read(try write("a\0b", "c.txt"), kind: "text")) {
            XCTAssertEqual($0 as? FileText.Problem, .notText)
        }
    }

    // MARK: Pages

    func testWhatTheMenuOffers() {
        XCTAssertEqual(FilePage.options(kind: "code", source: false), .init(source: false, wrap: true, size: true))
        XCTAssertEqual(FilePage.options(kind: "text", source: false), .init(source: false, wrap: false, size: true))
        XCTAssertEqual(FilePage.options(kind: "html", source: false), .init(source: true, wrap: false, size: false))
        XCTAssertEqual(FilePage.options(kind: "html", source: true), .init(source: true, wrap: true, size: true))
    }

    func testPagesOfHTML() {
        let page = FilePage.html(FileText(text: "<b>&"), kind: "text", language: nil, source: false, wrap: false, codeSize: 15)
        XCTAssertTrue(page.contains("&lt;b&gt;&amp;"))
        XCTAssertTrue(page.contains("--code-size: 15px"))
        XCTAssertTrue(FilePage.html(FileText(text: "let a = 1"), kind: "code", language: "swift", source: false, wrap: false, codeSize: 13)
            .contains("<span class=\"keyword\">let</span>"))
        let long = FileText(text: String(repeating: "let a = 1\n", count: FilePage.coloured / 10 + 1))
        let plain = FilePage.html(long, kind: "code", language: "swift", source: false, wrap: false, codeSize: 13)
        XCTAssertFalse(plain.contains("class=\"keyword\""), "a very long file stays quick")
        XCTAssertTrue(plain.contains("let a = 1"))
    }

    func testEveryFileHasItsOwnAddress() {
        let home = FilePage.home("task-main board-t_1-ä/../x")
        XCTAssertNotNil(URL(string: "https://\(home).artifact.lekora.invalid/")?.host)
        XCTAssertLessThanOrEqual(home.count, 63)
        XCTAssertNotEqual(home, FilePage.home("task-main board-t_1-b"))
        XCTAssertEqual(home, FilePage.home("task-main board-t_1-ä/../x"))
    }

    // MARK: Stepping

    func testSteps() {
        let files = ["a.stl", "b.png", "c.md"].map(file)
        var steps = FileSteps(files, first: "id-b.png")
        XCTAssertEqual(steps.words, "2 of 3")
        steps.next()
        steps.next()
        XCTAssertEqual(steps.index, 2)
        XCTAssertTrue(steps.isLast)
        steps.back(); steps.back(); steps.back()
        XCTAssertEqual(steps.index, 0)
        XCTAssertTrue(steps.isFirst)
        XCTAssertEqual(FileSteps(files, first: "gone").index, 0)
    }

    // MARK: Opening and closing

    @MainActor
    func testTheIPhonesKindsAreFetchedFirst() async throws {
        let here = try write("%PDF", "report.pdf")
        let opener = FileOpener(previews: { _ in true })
        let gate = Gate()
        var closes = 0
        opener.open(files("report.pdf") { _ in await gate.wait(); return here }) { closes += 1 }
        await Task.yield()
        XCTAssertNil(opener.preview, "nothing over the page while it's on its way")
        XCTAssertNil(opener.framed)
        opener.closed()
        XCTAssertEqual(closes, 0, "still opening: the row keeps its spinner")
        gate.open()
        try await until { opener.preview != nil }
        XCTAssertEqual(opener.preview, here)
        XCTAssertNil(opener.framed)
        opener.preview = nil
        opener.closed()
        XCTAssertEqual(closes, 1)
    }

    @MainActor
    func testEverythingElseOpensTheFrameAtOnce() {
        for name in ["bottle.stl", "a.md", "a.zip", "a.xyz"] {
            let opener = FileOpener(previews: { _ in true })
            var closes = 0
            opener.open(files(name) { _ in XCTFail("the frame fetches it"); throw CancellationError() }) { closes += 1 }
            XCTAssertEqual(opener.framed?.first, "id-\(name)")
            XCTAssertNil(opener.preview)
            opener.framed = nil
            opener.closed()
            XCTAssertEqual(closes, 1)
        }
    }

    @MainActor
    func testWhatTheIPhoneCannotShowAfterAllGetsTheFrame() async throws {
        let here = try write("", "report.pdf")
        let opener = FileOpener(previews: { _ in true })
        opener.open(files("report.pdf") { _ in here }) {}
        try await until { opener.framed != nil }
        XCTAssertNil(opener.preview, "an empty file would be a blank preview")
    }

    /// Tapped in a row: the same as in the frame, never a blank preview.
    @MainActor
    func testAWrongEndingOpenedDirectlyGetsTheFrame() async throws {
        for (name, content) in [("report.pdf", "<html>404</html>"), ("brief.docx", "# Hello")] {
            let here = try write(content, name)
            let opener = FileOpener(previews: { _ in true })
            opener.open(files(name) { _ in here }) {}
            try await until { opener.framed != nil }
            XCTAssertEqual(opener.framed?.first, "id-\(name)")
            XCTAssertNil(opener.preview)
        }
    }

    @MainActor
    func testAFailureIsSaid() async throws {
        let opener = FileOpener(previews: { _ in true })
        var closes = 0
        opener.open(files("report.pdf") { _ in throw HostError(code: "TIMEOUT", reason: "Your Hermes instance didn't answer in time.") }) { closes += 1 }
        try await until { opener.failure != nil }
        XCTAssertEqual(opener.failure?.name, "report.pdf")
        XCTAssertEqual(opener.failure?.words, "Your Hermes instance didn't answer in time.")
        XCTAssertEqual(opener.failure?.files.first, "id-report.pdf", "Try Again opens the same")
        XCTAssertEqual(closes, 1)
        XCTAssertNil(opener.preview)
    }

    @MainActor
    func testNothingOpensOverAnotherPage() async throws {
        let here = try write("%PDF", "report.pdf")
        let opener = FileOpener(previews: { _ in true })
        let gate = Gate()
        var closes = 0
        opener.open(files("report.pdf") { _ in await gate.wait(); return here }) { closes += 1 }
        await Task.yield()
        opener.left()
        XCTAssertEqual(closes, 1)
        gate.open()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(opener.preview)
        XCTAssertNil(opener.failure)
        // Another one opened while the first is on its way: only the last one shows.
        let (second, other) = (Gate(), try write("%PDF", "other.pdf"))
        opener.open(files("report.pdf") { _ in await second.wait(); return here }) {}
        opener.open(files("other.pdf") { _ in other }) {}
        try await until { opener.preview != nil }
        second.open()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(opener.preview, other)
        opener.open(nil) {}
        XCTAssertNil(opener.preview)
    }

    @MainActor
    func testNoFiles() {
        let opener = FileOpener(previews: { _ in true })
        var closes = 0
        opener.open(FilesToView(files: [], first: "x", load: { _ in throw CancellationError() })) { closes += 1 }
        XCTAssertNil(opener.framed)
        XCTAssertEqual(closes, 1)
    }

    func testTroubleInPlainWords() {
        XCTAssertTrue(FileTrouble(HostError(code: "DISCONNECTED", reason: "Not connected to the Hermes instance.")).offline)
        XCTAssertFalse(FileTrouble(HostError(code: "TIMEOUT", reason: "Slow")).offline)
        XCTAssertTrue(FileTrouble(HostError(code: "INVALID_MESSAGE", reason: "?")).words.hasPrefix("Update the Lekora plugin"))
        XCTAssertTrue(FileTrouble(URLError(.networkConnectionLost)).offline)
        XCTAssertEqual(FileTrouble(CancellationError()).words, "It stopped on the way.")
        XCTAssertEqual(FileTrouble(ModelReadError.empty).words, ModelReadError.empty.localizedDescription)
    }

    @MainActor
    func testLookingAtAFile() async throws {
        let bytes = try write("solid bottle", "download")
        let model = FileToView(id: "m", name: "bottle", mime: "model/stl", size: 12)
        let ready = try await FileReady.look(at: bytes, as: model, previews: { _ in false })
        XCTAssertEqual(ready.opening, .model)
        XCTAssertEqual(ready.fullName, "bottle.stl")
        XCTAssertEqual(ready.url?.lastPathComponent, "bottle.stl", "the reader and the iPhone go by the ending")
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(ready.url)), try Data(contentsOf: bytes))
        let unknown = try await FileReady.look(at: bytes, as: FileToView(id: "u", name: "NOTES", mime: "", size: 12), previews: { _ in false })
        XCTAssertEqual(unknown.opening, text)
        XCTAssertEqual(unknown.words, "Text")
        let empty = try await FileReady.look(at: write("", "e.pdf"), as: FileToView(id: "e", name: "e.pdf", mime: "", size: 0), previews: { _ in true })
        XCTAssertTrue(empty.empty)
    }

    func testAFilesOwnNameWhenItsShared() throws {
        let here = try write("x", "1F2E")
        let copy = try FileCopies.named("My bottle.stl", of: here, id: "a")
        XCTAssertEqual(copy.lastPathComponent, "My bottle.stl")
        XCTAssertEqual(try FileCopies.named("My bottle.stl", of: here, id: "a"), copy)
        XCTAssertEqual(try FileCopies.named("My bottle.stl", of: copy, id: "a"), copy, "it has its name already")
        XCTAssertEqual(FileCopies.safe("../../etc/passwd"), "passwd")
        XCTAssertEqual(FileCopies.safe(".."), "File")
        XCTAssertEqual(FileCopies.safe(""), "File")
        XCTAssertEqual(FileCopies.safe("/"), "_")
    }

    @MainActor
    func testAFileThatIsGoneSaysSo() async throws {
        let here = try write("%PDF", "gone.pdf")
        try FileManager.default.removeItem(at: here)
        for name in ["gone.pdf", "Another name.pdf"] {
            XCTAssertThrowsError(try FileCopies.named(name, of: here, id: "g")) {
                XCTAssertEqual($0.localizedDescription, "The file isn't on this iPhone any more.")
            }
        }
        let opener = FileOpener(previews: { _ in true })
        opener.open(files("gone.pdf") { _ in here }) {}
        try await until { opener.failure != nil }
        XCTAssertEqual(opener.failure?.words, "The file isn't on this iPhone any more.")
    }

    /// The page for what nobody can show has its own Share; the bar then has none.
    @MainActor
    func testOneShareButton() async throws {
        let zip = FileReady(file: file("a.zip"), fullName: "a.zip", opening: .none, url: nil)
        XCTAssertTrue(zip.cannotShow)
        let shown = try await FileReady.look(at: write("hi", "a.txt"), as: file("a.txt"), previews: { _ in true })
        XCTAssertFalse(shown.cannotShow)
        let empty = try await FileReady.look(at: write("", "b.txt"), as: file("b.txt"), previews: { _ in true })
        XCTAssertFalse(empty.cannotShow, "an empty file is still shared from the bar")
        XCTAssertEqual(empty.words, "Text")
    }

    // MARK: Helpers

    private func file(_ name: String) -> FileToView { FileToView(id: "id-\(name)", name: name, mime: generic, size: 100) }

    private func files(_ name: String, load: @escaping @MainActor (FileToView) async throws -> URL) -> FilesToView {
        FilesToView(files: [file(name)], first: "id-\(name)", load: load)
    }

    private lazy var folder: URL = {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FileViewerTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }()

    private func write(_ text: String, _ name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    @MainActor
    private func until(_ done: () -> Bool) async throws {
        for _ in 0..<200 where !done() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(done())
    }
}

/// Holds a fetch until it's let go.
@MainActor
private final class Gate {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}
