import XCTest
@testable import Lekora

/// Text files you write in a project (docs/projects.md, "Adding your own files"). Made-up data only.
final class ProjectNoteTests: XCTestCase {
    func testANewFileIsMarkdownUnlessTheNameSaysOtherwise() {
        XCTAssertEqual(ProjectNote.fileName(for: ""), "Note.md")
        XCTAssertEqual(ProjectNote.fileName(for: "  \n "), "Note.md")
        XCTAssertEqual(ProjectNote.fileName(for: "  Shed plan "), "Shed plan.md")
        XCTAssertEqual(ProjectNote.fileName(for: "plan.md"), "plan.md")
        XCTAssertEqual(ProjectNote.fileName(for: "list.TXT"), "list.TXT")
        XCTAssertEqual(ProjectNote.fileName(for: "costs.csv"), "costs.csv")
        XCTAssertEqual(ProjectNote.fileName(for: "Version 2.5"), "Version 2.5.md")
        XCTAssertEqual(ProjectNote.fileName(for: "Call Mr. Smith"), "Call Mr. Smith.md")
        XCTAssertEqual(ProjectNote.fileName(for: "report.pdf"), "report.pdf.md")
        XCTAssertEqual(ProjectNote.fileName(for: "Done."), "Done.md")
    }

    func testNamesCannotHideOrLeaveTheirFolder() {
        XCTAssertEqual(ProjectNote.fileName(for: "../a/b"), "-a-b.md")
        XCTAssertEqual(ProjectNote.fileName(for: "one\ntwo: three"), "one-two- three.md")
        XCTAssertEqual(ProjectNote.fileName(for: ".hidden"), "hidden.md")
        XCTAssertEqual(ProjectNote.fileName(for: "..."), "Note.md")
    }

    func testAVeryLongNameIsCutButKeepsItsEnding() {
        let name = ProjectNote.fileName(for: String(repeating: "é", count: 300) + ".txt")
        XCTAssertTrue(name.hasSuffix("é.txt"))
        XCTAssertLessThanOrEqual(name.utf8.count, ProjectNote.maxNameBytes)
    }

    func testEditingKeepsTheNameUnlessItIsChanged() {
        XCTAssertEqual(ProjectNote.fileName(for: "Makefile", replacing: "Makefile"), "Makefile")
        XCTAssertEqual(ProjectNote.fileName(for: "", replacing: "plan.md"), "plan.md")
        XCTAssertEqual(ProjectNote.fileName(for: "tool.go", replacing: "main.go"), "tool.go")
        XCTAssertEqual(ProjectNote.fileName(for: "tool", replacing: "main.go"), "tool.go")
        XCTAssertEqual(ProjectNote.fileName(for: "new list", replacing: "list.txt"), "new list.txt")
        XCTAssertEqual(ProjectNote.fileName(for: "list.md", replacing: "list.txt"), "list.md")
    }

    func testMime() {
        XCTAssertEqual(ProjectNote.mime(for: "a.md"), "text/markdown")
        XCTAssertEqual(ProjectNote.mime(for: "a.Markdown"), "text/markdown")
        XCTAssertEqual(ProjectNote.mime(for: "a.txt"), "text/plain")
        XCTAssertEqual(ProjectNote.mime(for: "a.json"), "text/plain")
    }

    func testOnlyTextOpens() {
        XCTAssertEqual(ProjectNote.text(from: Data("Héllo\n".utf8)), "Héllo\n")
        XCTAssertEqual(ProjectNote.text(from: Data()), "")
        XCTAssertEqual(ProjectNote.text(from: Data([0xEF, 0xBB, 0xBF] + Array("hi".utf8))), "hi")
        XCTAssertNil(ProjectNote.text(from: Data([0xFF, 0xD8, 0xFF, 0xE0])))
        XCTAssertNil(ProjectNote.text(from: Data([0x50, 0x4B, 0x00, 0x01])))
    }

    func testSaveReplacesAnEarlierTryThatArrived() {
        func file(_ id: String, added: Bool = true) -> ProjectFile {
            ProjectFile(file_id: id, name: "a.md", mime: "text/markdown", size: 1, kind: nil, profile_id: nil,
                        session_id: nil, at: nil, added: added)
        }
        XCTAssertEqual(ProjectNote.replacing(sent: ["f_2", "f_3"], original: "f_1", listed: [file("f_2")]), "f_2")
        XCTAssertEqual(ProjectNote.replacing(sent: ["f_2"], original: "f_1", listed: [file("f_1")]), "f_1")
        XCTAssertNil(ProjectNote.replacing(sent: ["f_2"], original: nil, listed: []))
    }

    func testTypedWordsAreKeptByFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lk-notes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = ProjectPending(folder: folder)
        let note = ProjectPending.Note(name: "Plan", text: "Dig first", opened: "", sent: ["f_1"], originalGone: false)
        kept.keep(note, instanceId: "inst", projectId: "pr_1", fileId: nil)
        XCTAssertEqual(kept.note(instanceId: "inst", projectId: "pr_1", fileId: nil), note)
        XCTAssertNil(kept.note(instanceId: "inst", projectId: "pr_1", fileId: "f_1"))
        XCTAssertNil(kept.note(instanceId: "inst", projectId: "pr_2", fileId: nil))
        kept.keep(nil, instanceId: "inst", projectId: "pr_1", fileId: nil)
        XCTAssertNil(kept.note(instanceId: "inst", projectId: "pr_1", fileId: nil))
    }
}
