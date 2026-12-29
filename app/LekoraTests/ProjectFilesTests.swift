import XCTest
@testable import Lekora

/// Files you add to a project, and its documents (docs/projects.md, protocol.md §33). Made-up data only.
@MainActor
final class ProjectFilesTests: XCTestCase {
    private var host: FakeHost!
    private var folder: URL!

    override func setUp() async throws {
        host = try FakeHost()
        host.profiles = [["profile_id": "default", "name": "Default", "avatar": "sparkles"],
                         ["profile_id": "juniper", "name": "Juniper", "avatar": "sparkles"]]
        host.history = []
        host.projects = [["project_id": "pr_1", "name": "Garden Shed", "icon": "🛠", "goal": "", "chats": [[String: String]](),
                          "updated_at": 1_800_000_000.0]]
        try await host.start()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("lk-project-files-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        host.stop()
        try? FileManager.default.removeItem(at: folder)
    }

    private func connected() async throws -> GatewayClient {
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default", "juniper"], activeProfileId: "juniper").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        gateway.fileCacheRoot = folder.appendingPathComponent("cache")
        await gateway.resumeSavedSession()
        return gateway
    }

    private func source(_ contents: String, name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        return url
    }

    private func payloads(_ type: String) -> [[String: Any]] {
        host.received(type: type).compactMap { $0["data"] as? [String: Any] }
    }

    private func add(_ contents: String, name: String, on gateway: GatewayClient) async throws -> ProjectFile {
        try await gateway.addProjectFile(at: try source(contents, name: name), name: name, mime: "text/markdown", to: "pr_1")
    }

    func testAddEditAndRemove() async throws {
        let gateway = try await connected()
        var progress: [Double] = []
        let file = try await gateway.addProjectFile(at: try source("# Cut list", name: "cuts.md"), name: "cuts.md",
                                                    mime: "text/markdown", to: "pr_1") { progress.append($0) }
        XCTAssertTrue(file.isAdded)
        XCTAssertTrue(file.isEditableText)
        XCTAssertNil(file.profile_id)
        XCTAssertEqual(progress.last, 1)
        XCTAssertEqual(host.received(type: "file.upload.begin").first?["profile_id"] as? String, "default",
                       "whichever agent is open")
        XCTAssertNil(try XCTUnwrap(payloads("projects.files.add").first)["replaces"])
        XCTAssertNotNil(gateway.cachedFileURL(file.file), "a copy stays on the phone")

        var detail = try await gateway.projectDetail("pr_1")
        XCTAssertEqual(detail.can_add_files, true)
        XCTAssertEqual(detail.files.map(\.file_id), [file.file_id])

        let edited = try await gateway.addProjectFile(at: try source("# Cut list, again", name: "cuts2.md"), name: "cuts.md",
                                                      mime: "text/markdown", to: "pr_1", replacing: file.file_id)
        XCTAssertEqual(payloads("projects.files.add").last?["replaces"] as? String, file.file_id)
        detail = try await gateway.projectDetail("pr_1")
        XCTAssertEqual(detail.files.map(\.file_id), [edited.file_id])

        try await gateway.removeProjectFile(edited.file_id, from: "pr_1")
        detail = try await gateway.projectDetail("pr_1")
        XCTAssertTrue(detail.files.isEmpty)
        do {
            try await gateway.removeProjectFile(edited.file_id, from: "pr_1")
            XCTFail("it's gone")
        } catch let error as HostError {
            XCTAssertEqual(error.code, "UNKNOWN_FILE")
        }
    }

    func testTryingAgainAfterALostAnswerAddsItOnce() async throws {
        let gateway = try await connected()
        let url = try source("# Cut list", name: "cuts.md")
        host.breaksAfterAddingFile = true
        do {
            _ = try await gateway.addProjectFile(at: url, name: "cuts.md", mime: "text/markdown", to: "pr_1")
            XCTFail("the answer is lost")
        } catch {}
        await gateway.resumeSavedSession()
        let back = await waitUntil { gateway.isOnline }
        XCTAssertTrue(back)

        let file = try await gateway.addProjectFile(at: url, name: "cuts.md", mime: "text/markdown", to: "pr_1")
        XCTAssertEqual(host.received(type: "file.upload.begin").count, 1)
        let detail = try await gateway.projectDetail("pr_1")
        XCTAssertEqual(detail.files.map(\.file_id), [file.file_id])
    }

    func testAnOlderPluginCannotAdd() async throws {
        host.canAddFiles = false
        let gateway = try await connected()
        let detail = try await gateway.projectDetail("pr_1")
        XCTAssertNil(detail.can_add_files)
        XCTAssertNil(detail.documents)
    }

    func testSentFromTheProjectWithoutUploadingAgain() async throws {
        let gateway = try await connected()
        let file = try await add("# Cut list", name: "cuts.md", on: gateway)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("cache"))  // not on the phone any more

        let item = try await gateway.projectAttachment(for: file)
        XCTAssertEqual(item.name, "cuts.md")
        XCTAssertEqual(item.url.lastPathComponent, "cuts.md")
        XCTAssertEqual(item.uploaded, file.file)
        XCTAssertEqual(try String(contentsOf: item.url, encoding: .utf8), "# Cut list", "fetched")

        let uploads = host.received(type: "file.upload.begin").count
        try gateway.sendFiles([item], text: "Read this", to: "juniper")
        XCTAssertEqual(gateway.timeline.entries(for: "juniper").first?.files, [file.file], "shown straight away")
        let sent = await waitUntil { self.host.sentFiles == [[file.file_id]] }
        XCTAssertTrue(sent)
        XCTAssertEqual(host.received(type: "file.upload.begin").count, uploads)
        let done = await waitUntil { gateway.queuedCount == 0 }
        XCTAssertTrue(done)
        XCTAssertNotNil(gateway.cachedFileURL(file.file))
    }

    /// From Project's copy of a document says which one, so the project doesn't list it twice.
    func testACopyOfADocumentSaysSo() async throws {
        let gateway = try await connected()
        var item = LKPendingAttachment(url: try source("# Plan", name: "plan.md"), name: "plan.md",
                                       mime: "text/markdown", size: 6)
        item.copyOf = "art_1"
        gateway.disconnect()  // kept with the message until it can go
        try gateway.sendFiles([item], text: "", to: "juniper")
        XCTAssertEqual(gateway.outbox.first?.files.first?.copyOf, "art_1")
        let kept = try JSONDecoder().decode(OutgoingFile.self,
                                            from: JSONEncoder().encode(try XCTUnwrap(gateway.outbox.first?.files.first)))
        XCTAssertEqual(kept.copyOf, "art_1")
        await gateway.resumeSavedSession()
        let sent = await waitUntil { self.host.sentFiles.count == 1 }
        XCTAssertTrue(sent)
        XCTAssertEqual((host.received(type: "file.upload.begin").last?["data"] as? [String: Any])?["copy_of"] as? String,
                       "art_1")

        _ = try await add("# Cut list", name: "cuts.md", on: gateway)
        XCTAssertNil((host.received(type: "file.upload.begin").last?["data"] as? [String: Any])?["copy_of"],
                     "an ordinary file")
    }

    func testWrittenOfflineStillGoesByItsId() async throws {
        let gateway = try await connected()
        let file = try await add("# Cut list", name: "cuts.md", on: gateway)
        let item = try await gateway.projectAttachment(for: file)
        let uploads = host.received(type: "file.upload.begin").count

        gateway.disconnect()
        try gateway.sendFiles([item], text: "Later", to: "juniper")
        try FileManager.default.removeItem(at: item.url.deletingLastPathComponent())  // as the message bar does
        XCTAssertEqual(gateway.outbox.first?.files.first?.uploaded, file.file)
        await gateway.resumeSavedSession()

        let sent = await waitUntil { self.host.sentFiles == [[file.file_id]] }
        XCTAssertTrue(sent)
        XCTAssertEqual(host.received(type: "file.upload.begin").count, uploads)
    }

    /// A file sent in one of the project's chats (another agent's) goes by its id too.
    func testAChatsFileAlsoGoesByItsId() async throws {
        let gateway = try await connected()
        let meta = host.storeFile(Data("%PDF".utf8), name: "report.pdf", mime: "application/pdf")
        let file = ProjectFile(file_id: try XCTUnwrap(meta["file_id"] as? String), name: "report.pdf",
                               mime: "application/pdf", size: 4, kind: "document", profile_id: "default",
                               session_id: "s", at: nil, added: false)
        let item = try await gateway.projectAttachment(for: file)
        XCTAssertEqual(item.uploaded, file.file)
        XCTAssertEqual(try Data(contentsOf: item.url), Data("%PDF".utf8))

        try gateway.sendFiles([item], text: "", to: "juniper")
        XCTAssertEqual(gateway.timeline.entries(for: "juniper").first?.files, [file.file])
        let sent = await waitUntil { self.host.sentFiles == [[file.file_id]] }
        XCTAssertTrue(sent)
        XCTAssertTrue(host.received(type: "file.upload.begin").isEmpty)
        XCTAssertNotNil(gateway.cachedFileURL(file.file), "its picture is there")
    }

    func testWhatCanBeEdited() {
        func file(_ name: String, _ mime: String, size: Int = 10, added: Bool? = true) -> ProjectFile {
            ProjectFile(file_id: "f", name: name, mime: mime, size: size, kind: nil, profile_id: nil, session_id: nil,
                        at: nil, added: added)
        }
        XCTAssertTrue(file("a.txt", "text/plain").isEditableText)
        XCTAssertTrue(file("Notes.MD", "application/octet-stream").isEditableText)
        XCTAssertTrue(file("a.markdown", "application/octet-stream", size: 512 * 1024).isEditableText)
        XCTAssertFalse(file("a.txt", "text/plain", size: 512 * 1024 + 1).isEditableText)
        XCTAssertFalse(file("a.txt", "text/plain", added: false).isEditableText)
        XCTAssertFalse(file("a.txt", "text/plain", added: nil).isEditableText)
        XCTAssertFalse(file("a.pdf", "application/pdf").isEditableText)
    }

    func testDocumentsOpenUnderTheAgentThatMadeThem() async throws {
        host.artifacts = [["artifact_id": "art_1", "title": "Launch plan", "kind": "markdown", "versions": ["# Plan"]]]
        host.projectDocuments = ["pr_1": [["artifact_id": "art_1", "title": "Launch plan", "kind": "markdown", "version": 1,
                                           "updated_at": "2026-12-28T10:00:00Z", "excerpt": "# Plan",
                                           "profile_id": "default", "session_id": "s"]]]
        let gateway = try await connected()  // juniper's chat is the open one
        let detail = try await gateway.projectDetail("pr_1")
        let document = try XCTUnwrap(detail.documents?.first)
        XCTAssertNil(document.language)
        XCTAssertEqual(document.card.title, "Launch plan")
        XCTAssertEqual(document.card.excerpt, "# Plan")

        let opened = try await gateway.artifact(document.artifact_id, in: document.profile_id)
        XCTAssertEqual(opened.content, "# Plan")
        XCTAssertEqual(host.received(type: "artifact.get").last?["profile_id"] as? String, "default")
    }

    // MARK: On their way

    private var key: ProjectKey { ProjectKey(instanceId: host.instanceId, projectId: "pr_1") }
    private var pending: ProjectPending { ProjectPending(folder: folder.appendingPathComponent("pending")) }

    private func uploads() -> ProjectUploads {
        let uploads = ProjectUploads(kept: pending)
        uploads.retryPause = 0.05
        return uploads
    }

    /// A copy in a folder of its own, as the camera hands one over.
    private func taken(_ name: String) throws -> ProjectUploads.Source {
        let own = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        let url = own.appendingPathComponent(name)
        try Data("# Shed".utf8).write(to: url)
        return .copied(LKPendingAttachment(url: url, name: name, mime: "text/markdown", size: 6))
    }

    private func added() -> Int { host.received(type: "projects.files.add").count }

    func testCancellingAFileThatNeverArrivesLetsTheNextOneThrough() async throws {
        let gateway = try await connected()
        let stuck = try source("never", name: "cloud.md")
        let holding = expectation(description: "held")
        let release = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            // Reading it has to wait for this, as for a file still in the cloud.
            NSFileCoordinator().coordinate(writingItemAt: stuck, options: [], error: nil) { _ in
                holding.fulfill()
                release.wait()
            }
        }
        await fulfillment(of: [holding], timeout: 5)
        defer { release.signal() }

        let uploads = uploads()
        uploads.add([.file(stuck), .file(try source("# Next", name: "next.md"))], to: key, through: gateway)
        let fetching = await waitUntil { uploads.items.first?.stage == .preparing }
        XCTAssertTrue(fetching)
        uploads.clear([try XCTUnwrap(uploads.items.first).id])

        let went = await waitUntil { self.added() == 1 }
        XCTAssertTrue(went)
        XCTAssertEqual(uploads.items.map(\.name), ["next.md"])
        XCTAssertEqual(host.received(type: "file.upload.begin").count, 1)
    }

    func testCancelledBeforeItJoinsTheProject() async throws {
        let gateway = try await connected()
        var wanted = true
        do {
            _ = try await gateway.addProjectFile(at: try source("# Cut list", name: "cuts.md"), name: "cuts.md",
                                                 mime: "text/markdown", to: "pr_1", wanted: { wanted },
                                                 uploaded: { _ in wanted = false })
            XCTFail("it was cancelled")
        } catch is CancellationError {}
        XCTAssertEqual(added(), 0)
    }

    func testWaitsForAConnection() async throws {
        let gateway = try await connected()
        gateway.disconnect()
        let uploads = uploads()
        uploads.add([try taken("photo.md")], to: key, through: gateway)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(uploads.items.map(\.stage), [.waiting])

        await gateway.resumeSavedSession()
        let went = await waitUntil { !uploads.finished(in: self.key).isEmpty }
        XCTAssertTrue(went)
        XCTAssertTrue(pending.uploads().isEmpty, "nothing left to keep")
    }

    func testStartsAgainAfterTheConnectionIsLost() async throws {
        let gateway = try await connected()
        host.cutsUploadAfter = 1
        let uploads = uploads()
        uploads.add([try taken("photo.md")], to: key, through: gateway)
        let cut = await waitUntil { !gateway.isOnline }
        XCTAssertTrue(cut)
        XCTAssertEqual(uploads.failures(in: key), 0)

        await gateway.resumeSavedSession()
        let went = await waitUntil { !uploads.finished(in: self.key).isEmpty }
        XCTAssertTrue(went)
        XCTAssertEqual(added(), 1)
    }

    func testAShutDownClientSendsNothingMore() async throws {
        let gateway = try await connected()
        gateway.disconnect()
        let uploads = uploads()
        uploads.add([try taken("photo.md")], to: key, through: gateway)
        gateway.shutDown()
        let stopped = await waitUntil { uploads.failures(in: self.key) == 1 }
        XCTAssertTrue(stopped)
        XCTAssertTrue(uploads.canRetry(try XCTUnwrap(uploads.items.first)))
        XCTAssertTrue(host.received(type: "file.upload.begin").isEmpty)
    }

    func testStillThereAfterTheAppCloses() async throws {
        let offline = try await connected()
        offline.disconnect()
        let before = uploads()
        before.add([try taken("photo.md"), .file(try source("x", name: "picked.md"))], to: key, through: offline)
        let got = await waitUntil { before.items.first?.stage == .waiting }
        XCTAssertTrue(got)

        let after = uploads()  // the app opened again
        XCTAssertEqual(after.items.map(\.name), ["photo.md", "picked.md"])
        XCTAssertEqual(after.failures(in: key), 2)
        let photo = after.items[0], picked = after.items[1]
        XCTAssertTrue(after.canRetry(photo))
        XCTAssertTrue(after.asksBeforeRemoving(photo), "it's the only copy")
        XCTAssertFalse(after.canRetry(picked))
        XCTAssertFalse(after.asksBeforeRemoving(picked))

        let online = try await connected()
        after.retry(photo, through: online)
        let went = await waitUntil { !after.finished(in: self.key).isEmpty }
        XCTAssertTrue(went)
        XCTAssertEqual(pending.uploads().map(\.name), ["picked.md"])
        after.forget(instanceId: host.instanceId)
        XCTAssertTrue(after.items.isEmpty)
        XCTAssertTrue(pending.uploads().isEmpty)
        before.forget(key)
    }

    func testAFailedRowGoesOnceItsFileIsListed() {
        let row = ProjectPending.Upload(id: UUID(), instanceId: key.instanceId, projectId: key.projectId, name: "cuts.md",
                                        onlyCopy: false, uploaded: "f_1")
        pending.keep([row], instanceId: key.instanceId, projectId: key.projectId)
        let uploads = uploads()
        func file(_ id: String) -> ProjectFile {
            ProjectFile(file_id: id, name: "cuts.md", mime: "text/markdown", size: 1, kind: nil, profile_id: nil,
                        session_id: nil, at: nil, added: true)
        }
        XCTAssertTrue(uploads.landed(in: key, listed: [file("f_2")]).isEmpty)
        XCTAssertEqual(uploads.landed(in: key, listed: [file("f_1")]), [row.id])
    }

    func testSavingTextAgainAfterALostAnswerKeepsOneFile() async throws {
        let gateway = try await connected()
        host.breaksAfterAddingFile = true
        var sent: [String] = []
        do {
            _ = try await gateway.addProjectFile(at: try source("# One", name: "a.md"), name: "a.md",
                                                 mime: "text/markdown", to: "pr_1", uploaded: { sent.append($0) })
            XCTFail("the answer is lost")
        } catch {}
        XCTAssertEqual(sent.count, 1)
        await gateway.resumeSavedSession()
        let back = await waitUntil { gateway.isOnline }
        XCTAssertTrue(back)

        let listed = try await gateway.projectDetail("pr_1").files
        let replacing = ProjectNote.replacing(sent: sent, original: nil, listed: listed)
        XCTAssertEqual(replacing, sent.first)
        let file = try await gateway.addProjectFile(at: try source("# One, more", name: "b.md"), name: "a.md",
                                                    mime: "text/markdown", to: "pr_1", replacing: replacing)
        let detail = try await gateway.projectDetail("pr_1")
        XCTAssertEqual(detail.files.map(\.file_id), [file.file_id])
    }
}
