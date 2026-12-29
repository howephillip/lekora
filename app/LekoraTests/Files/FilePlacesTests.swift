import SwiftUI
import XCTest
@testable import Lekora

/// Files in the rows of the Board and the chats (docs/file-viewer.md): what they say, their pictures, opening them,
/// and fetching them once however many wait.
@MainActor
final class FilePlacesTests: XCTestCase {
    private var host: FakeHost!
    private var root: URL!

    override func setUp() async throws {
        host = try FakeHost()
        host.profiles = [["profile_id": "default", "name": "Default", "avatar": "sparkles"],
                         ["profile_id": "juniper", "name": "Juniper", "avatar": "cube"]]
        host.history = []
        try await host.start()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("lk-places-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        host.stop()
        try? FileManager.default.removeItem(at: root)
    }

    private func connected() async throws -> GatewayClient {
        let store = InMemoryCredentialStore()
        try SavedHost(instanceId: host.instanceId, instanceName: host.instanceName, deviceId: "dev_1",
                      deviceToken: host.acceptedDeviceToken, endpoints: [host.endpoint],
                      enabledProfileIds: ["default"], activeProfileId: "default").save(to: store)
        let gateway = GatewayClient(keychain: store, requireTLS: false)
        gateway.fileCacheRoot = root.appendingPathComponent("files")
        await gateway.resumeSavedSession()
        return gateway
    }

    /// A file on task t_1, and its task's own name in this test, so no copy from another test is there already.
    private func onTask(_ data: Data, name: String = "body.stl", by: String? = "Phillip") -> (file: KanbanFile, task: String) {
        let task = "t_\(UUID().uuidString.prefix(8))"
        host.kanbanTasks.append(["id": task, "title": "x", "status": "done", "assignee": "juniper"])
        host.kanbanFiles[task] = [(meta: ["id": 1, "name": name, "mime": "model/stl", "size": data.count, "by": by ?? NSNull(),
                                          "created_at": 1_794_800_000], data: data)]
        return (KanbanFile(id: 1, name: name, size: data.count, mime: "model/stl", by: by, created_at: nil), task)
    }

    private func reads() -> Int { host.received(type: "kanban.file").count + host.received(type: "file.read").count }

    private func refusal(_ action: () async throws -> Void) async -> HostError? {
        do { try await action() } catch { return error as? HostError }
        return nil
    }

    // MARK: What a row says

    func testWhatARowSays() {
        let file = FileToView(id: "1", name: "water_bottle_body.stl", mime: "model/stl", size: 493_000)
        XCTAssertEqual(file.words(by: "Juniper"), "3D model · 493 KB · Juniper")
        XCTAssertEqual(file.words(), "3D model · 493 KB")
        XCTAssertEqual(file.spoken(by: "Juniper"), "water_bottle_body.stl, 3D model, 493 KB, from Juniper")
        XCTAssertEqual(file.spoken(by: "You"), "water_bottle_body.stl, 3D model, 493 KB, from you")
        XCTAssertEqual(file.spoken(), "water_bottle_body.stl, 3D model, 493 KB")
    }

    func testWhoPutItThere() {
        let agents = [ProfileData(profile_id: "juniper", name: "Juniper", avatar: "cube")]
        func who(_ by: String?, assignee: String? = "juniper") -> String? {
            KanbanFile(id: 1, name: "a.stl", size: 1, mime: "", by: by, created_at: nil)
                .author(assignee: assignee, profiles: agents) { $0 == "Phillip" }
        }
        XCTAssertEqual(who("kanban_complete"), "Juniper", "Hermes' tool, not a person")
        XCTAssertEqual(who("kanban_attach_url"), "Juniper")
        XCTAssertEqual(who("agent"), "Juniper")
        XCTAssertNil(who("kanban_complete", assignee: nil))
        XCTAssertNil(who("agent", assignee: ""))
        XCTAssertEqual(who("Phillip"), "You")
        XCTAssertEqual(who("juniper", assignee: "default"), "Juniper")
        XCTAssertEqual(who("dashboard"), "dashboard")
        XCTAssertNil(who(nil))
    }

    func testSymbols() {
        XCTAssertEqual(LKFileText.symbol(name: "a.STL", mime: "application/octet-stream"), "cube.transparent")
        XCTAssertEqual(LKFileText.symbol(name: "a", mime: "model/gltf-binary"), "cube.transparent")
        XCTAssertEqual(LKFileText.symbol(name: "a.step", mime: "application/octet-stream"), "compass.drawing")
        XCTAssertEqual(LKFileText.symbol(name: "a.dwg", mime: "image/vnd.dwg"), "compass.drawing")
        XCTAssertEqual(LKFileText.symbol(name: "a.png", mime: "image/png"), "photo")
        for name in ["cube.transparent", "compass.drawing"] { XCTAssertNotNil(UIImage(systemName: name), name) }
        XCTAssertTrue(ModelReader.extensions.isSubset(of: LKFileText.models))
    }

    func testWhichFilesGetAPicture() {
        func kind(_ name: String, _ mime: String = "application/octet-stream", _ size: Int = 1000) -> FilePicture.Kind? {
            FilePicture.kind(of: FileToView(id: "1", name: name, mime: mime, size: size))
        }
        for ext in ModelReader.extensions { XCTAssertEqual(kind("a.\(ext)"), .model, ext) }
        XCTAssertEqual(kind("a.jpg", "image/jpeg"), .photo)
        XCTAssertEqual(kind("a.heic"), .photo, "whatever type it was sent as")
        XCTAssertNil(kind("a.svg", "image/svg+xml"))
        XCTAssertNil(kind("a.dwg", "image/vnd.dwg"))
        XCTAssertNil(kind("a.step"), "reading a CAD file is too much work for a row's picture")
        XCTAssertNil(kind("a", "model/iges"))
        XCTAssertNil(kind("a.pdf", "application/pdf"))
        XCTAssertNil(kind("a.stl", "model/stl", FilePicture.maxBytes + 1), "too big to fetch for a picture")
        XCTAssertNil(kind("a.stl", "model/stl", 0))
    }

    /// iOS can't draw every image: those were grey squares in the chat that never filled.
    func testOnlyImagesTheIPhoneCanDrawAreShownAsPictures() async throws {
        func image(_ name: String, _ mime: String) -> ChatFile { ChatFile(file_id: name, name: name, mime: mime, size: 3000, kind: "image") }
        for (name, mime) in [("a.jpg", "image/jpeg"), ("a.PNG", "image/png"), ("a.heic", "image/heic"), ("a.gif", "image/gif"),
                             ("a.webp", "image/webp"), ("photo", "image/jpeg"), ("photo.v2", "image/png")] {
            XCTAssertTrue(image(name, mime).isPhoto, name)
        }
        let svg = image("logo.svg", "image/svg+xml")
        for file in [svg, image("logo", "image/svg+xml"), image("plan.dwg", "image/vnd.dwg"), image("plan.dxf", "image/vnd.dxf"),
                     image("a.xyz", "image/x-unknown")] {
            XCTAssertFalse(file.isPhoto, file.name)
            XCTAssertNil(FilePicture.kind(of: FileToView(file)), file.name)
        }
        XCTAssertFalse(ChatFile(file_id: "1", name: "a.png", mime: "image/png", size: 1, kind: "document").isPhoto)
        XCTAssertEqual(FileToView(svg).words(), "\(FileWords.kind(name: "logo.svg", mime: "image/svg+xml")) · 3 KB")

        let gateway = try await connected()
        let photo = image("a.png", "image/png")
        let files = FilesToView([svg, photo], first: svg, from: gateway)
        XCTAssertEqual(files.files.map(\.name), ["a.png", "logo.svg"], "as shown: the row comes after the photos")
        XCTAssertEqual(files.first, "chat-logo.svg")
    }

    // MARK: Opening

    func testAMessagesFilesInTheOrderShown() async throws {
        let gateway = try await connected()
        func file(_ id: String, _ kind: String) -> ChatFile { ChatFile(file_id: id, name: id, mime: "\(kind)/png", size: 1, kind: kind) }
        let model = file("m", "document"), photo = file("p", "image"), song = file("s", "audio")
        let files = FilesToView([model, song, photo], first: model, from: gateway)
        XCTAssertEqual(files.files.map(\.id), ["chat-p", "chat-m"], "photos first; audio plays in the chat")
        XCTAssertEqual(files.first, "chat-m")
        let gone = await refusal { _ = try await files.load(FileToView(song)) }
        XCTAssertEqual(gone?.reason, "This file isn't here any more.")
    }

    /// Delivered while you look at them: the chat's own copies are gone then, and Hermes never knew these ids.
    func testFilesJustSentStayOpenOnceDelivered() async throws {
        let gateway = try await connected()
        gateway.disconnect()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let waiting = try ["a", "b"].map { letter -> LKPendingAttachment in
            let place = root.appendingPathComponent(letter)
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            let url = place.appendingPathComponent("part.stl")  // the same name twice
            try Data("solid \(letter)".utf8).write(to: url)
            return LKPendingAttachment(url: url, name: "part.stl", mime: "model/stl", size: 7)
        }
        try gateway.sendFiles(waiting, text: "Two parts", to: "default")
        let sent = try XCTUnwrap(gateway.timeline.entries(for: "default").last { $0.role == .user }?.files)
        XCTAssertTrue(sent.allSatisfy { $0.file_id.hasPrefix("local-") })
        var files: FilesToView? = FilesToView(sent, first: sent[1], from: gateway)
        let own = try sent.map { try XCTUnwrap(gateway.cachedFileURL($0)) }

        await gateway.resumeSavedSession()
        let delivered = await waitUntil { gateway.queuedCount == 0 }
        XCTAssertTrue(delivered)
        XCTAssertFalse(own.contains { FileManager.default.fileExists(atPath: $0.path) })
        let asked = reads()
        var copies: [URL] = []
        for (index, letter) in ["a", "b"].enumerated() {
            let load = try XCTUnwrap(files?.load), file = try XCTUnwrap(files?.files[index])
            let url = try await load(file)
            XCTAssertEqual(try Data(contentsOf: url), Data("solid \(letter)".utf8), "both can still be seen and shared")
            XCTAssertEqual(url.lastPathComponent, "part.stl")
            copies.append(url)
        }
        XCTAssertEqual(reads(), asked, "Hermes isn't asked for an id it never had")

        files = nil  // closed
        XCTAssertFalse(copies.contains { FileManager.default.fileExists(atPath: $0.path) }, "the copies go with the viewer")

        let late = FilesToView(sent, first: sent[0], from: gateway)
        let gone = await refusal { _ = try await late.load(late.files[0]) }
        XCTAssertEqual(gone?.reason, "This file isn't here any more.")
        XCTAssertEqual(reads(), asked)
    }

    func testATasksFilesOpenInOrder() async throws {
        let gateway = try await connected()
        let (body, task) = onTask(Data("solid body".utf8))
        let cap = KanbanFile(id: 2, name: "cap.stl", size: 3, mime: "model/stl", by: nil, created_at: nil)
        let files = FilesToView([body, cap], first: cap, of: task, on: "default", from: gateway)
        XCTAssertEqual(files.files.map(\.id), ["task-default-\(task)-1", "task-default-\(task)-2"])
        XCTAssertEqual(files.first, "task-default-\(task)-2")
        let url = try await files.load(files.files[0])
        XCTAssertEqual(try Data(contentsOf: url), Data("solid body".utf8))
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    /// The rows' state, without a screen.
    private final class Screen {
        var opened: FilesToView?
        var waiting: String?
        var failure: Error?
        /// Files being fetched, finished by the test.
        var fetching: [String: CheckedContinuation<URL, Error>] = [:]

        @MainActor func tap(_ file: FileToView, here: Bool = false) {
            FilesToView(files: [file], first: file.id) { file in
                try await withCheckedThrowingContinuation { self.fetching[file.id] = $0 }
            }
            .open(in: Binding(get: { self.opened }, set: { self.opened = $0 }),
                  waiting: Binding(get: { self.waiting }, set: { self.waiting = $0 }), here: here) { self.failure = $0 }
        }
    }

    private let pdf = FileToView(id: "pdf", name: "a.pdf", mime: "application/pdf", size: 9)
    private let other = FileToView(id: "other", name: "b.pdf", mime: "application/pdf", size: 9)
    private let model = FileToView(id: "stl", name: "a.stl", mime: "model/stl", size: 9)

    func testLekorasKindsOpenAtOnceTheIPhonesWaitInTheRow() async throws {
        let screen = Screen()
        screen.tap(model)
        XCTAssertEqual(screen.opened?.first, "stl", "it loads inside the viewer")
        XCTAssertNil(screen.waiting)

        screen.opened = nil
        screen.tap(pdf)
        XCTAssertNil(screen.opened)
        XCTAssertEqual(screen.waiting, "pdf")
        let asked = await waitUntil { screen.fetching["pdf"] != nil }
        XCTAssertTrue(asked)
        screen.fetching["pdf"]?.resume(returning: root)
        let opened = await waitUntil { screen.opened?.first == "pdf" && screen.waiting == nil }
        XCTAssertTrue(opened)

        screen.opened = nil
        screen.tap(pdf, here: true)
        XCTAssertEqual(screen.opened?.first, "pdf", "on the phone already: no spinner")
    }

    func testNothingOpensByItself() async throws {
        let screen = Screen()
        screen.tap(pdf)
        screen.tap(other)
        XCTAssertEqual(screen.waiting, "other")
        let asked = await waitUntil { screen.fetching.count == 2 }
        XCTAssertTrue(asked)
        screen.fetching["pdf"]?.resume(returning: root)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(screen.opened, "another file was tapped meanwhile")
        XCTAssertEqual(screen.waiting, "other")

        screen.waiting = nil  // gone back, or something else opened (`letsGo`)
        screen.fetching["other"]?.resume(returning: root)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(screen.opened)
    }

    func testAFileThatDoesntComeSaysWhyOnlyIfYouStillWait() async throws {
        let screen = Screen()
        let lost = HostError(code: "DISCONNECTED", reason: "The connection to the Hermes instance was lost.")
        screen.tap(pdf)
        let asked = await waitUntil { screen.fetching["pdf"] != nil }
        XCTAssertTrue(asked)
        screen.fetching["pdf"]?.resume(throwing: lost)
        let said = await waitUntil { screen.failure != nil && screen.waiting == nil }
        XCTAssertTrue(said)
        XCTAssertNil(screen.opened)

        screen.failure = nil
        screen.tap(other)
        let again = await waitUntil { screen.fetching["other"] != nil }
        XCTAssertTrue(again)
        screen.waiting = nil
        screen.fetching["other"]?.resume(throwing: lost)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(screen.failure)
    }

    // MARK: Fetching

    func testAPictureAndATapShareOneDownload() async throws {
        let gateway = try await connected()
        let data = Data((0..<400).map { UInt8($0 % 251) })
        let (file, task) = onTask(data)
        async let picture = gateway.pictureFile(file, of: task, on: "default")
        async let tap = gateway.taskFile(file, of: task, on: "default")
        let (one, two) = try await (picture, tap)
        XCTAssertEqual(one, two)
        XCTAssertEqual(try Data(contentsOf: two), data)
        XCTAssertEqual(reads(), 100, "each 4-byte piece once")
        _ = try await gateway.taskFile(file, of: task, on: "default")
        XCTAssertEqual(reads(), 100, "then the phone's copy")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: two.deletingLastPathComponent().path), ["body.stl"],
                       "nothing half-fetched left behind")
        try? FileManager.default.removeItem(at: two.deletingLastPathComponent())
    }

    func testClosingTheViewerDoesntStopTheOthersDownload() async throws {
        let gateway = try await connected()
        let data = Data(count: 2000)
        let (file, task) = onTask(data)
        let viewer = Task { try await gateway.taskFile(file, of: task, on: "default") }
        let began = await waitUntil { self.reads() > 2 }
        XCTAssertTrue(began)
        let row = Task { await gateway.pictureFile(file, of: task, on: "default") }
        viewer.cancel()
        let got = await row.value
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(got)).count, 2000)

        let meta = host.storeFile(data, name: "cap.stl", mime: "model/stl")
        let sent = try JSONDecoder().decode(ChatFile.self, from: JSONSerialization.data(withJSONObject: meta))
        let before = reads()
        let first = Task { try await gateway.fileURL(for: sent) }
        let going = await waitUntil { self.reads() > before + 2 }
        XCTAssertTrue(going)
        let second = Task { await gateway.pictureFile(sent) }
        first.cancel()
        let other = await second.value
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(other)).count, 2000)
        XCTAssertEqual(reads(), before + 500)
    }

    func testAFileThatChangesOnTheWayEndsInAnError() async throws {
        let gateway = try await connected()
        let (file, task) = onTask(Data(count: 4000))
        let fetch = Task { await refusal { _ = try await gateway.taskFile(file, of: task, on: "default") } }
        let began = await waitUntil { self.reads() > 2 }
        XCTAssertTrue(began)
        host.kanbanFiles[task]?[0].data = Data(count: 5000)
        let why = await fetch.value
        XCTAssertEqual(why?.reason, "The file changed while it was being fetched. Try again.")
        XCTAssertNil(gateway.cachedTaskFile(file, of: task, on: "default"), "no broken file is kept")
        let url = try await gateway.taskFile(file, of: task, on: "default")
        XCTAssertEqual(try Data(contentsOf: url).count, 5000, "trying again fetches it as it is now")
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    func testALostConnectionEndsInPlainWords() async throws {
        let gateway = try await connected()
        let (file, task) = onTask(Data(count: 4000))
        let fetch = Task { await refusal { _ = try await gateway.taskFile(file, of: task, on: "default") } }
        let began = await waitUntil { self.reads() > 2 }
        XCTAssertTrue(began)
        host.stop()
        let why = await fetch.value
        XCTAssertEqual(why?.code, "DISCONNECTED")
        XCTAssertTrue(["The connection to the Hermes instance was lost.", "Not connected to the Hermes instance."].contains(why?.reason ?? ""),
                      why?.reason ?? "no words")
        XCTAssertNil(gateway.cachedTaskFile(file, of: task, on: "default"))
    }

    func testAnOddNameStaysInItsFolder() async throws {
        let gateway = try await connected()
        for name in ["..", ".", "", "/", "../../x.stl"] {
            let (file, task) = onTask(Data("abcdef".utf8), name: name)
            let url = try await gateway.taskFile(file, of: task, on: "default")
            XCTAssertEqual(try Data(contentsOf: url), Data("abcdef".utf8), name)
            XCTAssertTrue(url.deletingLastPathComponent().lastPathComponent.hasSuffix("\(task)-1"), url.path)
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
    }

    func testACallsVoiceComesBeforePictures() async throws {
        let gateway = try await connected()
        let (file, task) = onTask(Data(count: 4000))
        let picture = Task { await gateway.pictureFile(file, of: task, on: "default") }
        let began = await waitUntil { self.reads() > 2 }
        XCTAssertTrue(began)
        gateway.callStarted(in: "default")
        try await Task.sleep(nanoseconds: 200_000_000)
        let paused = reads()
        XCTAssertLessThan(paused, 1000)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(reads(), paused, "it waits for the call to end")

        let (second, secondTask) = onTask(Data(count: 40))
        let none = await gateway.pictureFile(second, of: secondTask, on: "default")
        XCTAssertNil(none, "nothing new is fetched for a picture")
        XCTAssertEqual(reads(), paused)

        let url = try await gateway.taskFile(file, of: task, on: "default")
        XCTAssertEqual(try Data(contentsOf: url).count, 4000, "a tap goes ahead, also during the call")
        let during = await picture.value
        XCTAssertNil(during, "it's here now, but reading and drawing it waits too")
        let again = await gateway.pictureFile(file, of: task, on: "default")
        XCTAssertNil(again)
        let meta = host.storeFile(Data(count: 40), name: "cap.stl", mime: "model/stl")
        let sent = try JSONDecoder().decode(ChatFile.self, from: JSONSerialization.data(withJSONObject: meta))
        _ = try await gateway.fileURL(for: sent)
        let inChat = await gateway.pictureFile(sent)
        XCTAssertNil(inChat)

        gateway.callEnded(in: "default")
        let after = await gateway.pictureFile(file, of: task, on: "default")
        XCTAssertEqual(after, url)
        let afterInChat = await gateway.pictureFile(sent)
        XCTAssertNotNil(afterInChat)
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    // MARK: Pictures

    private func photo(_ name: String = "a.png") throws -> (file: FileToView, url: URL) {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 400)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
        }
        let data = try XCTUnwrap(image.pngData())
        let url = root.appendingPathComponent("\(UUID().uuidString)-\(name)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try data.write(to: url)
        return (FileToView(id: "chat-\(name)", name: name, mime: "image/png", size: data.count), url)
    }

    func testAPictureIsMadeOnceAndForgottenWithItsInstance() async throws {
        let folder = root.appendingPathComponent("pictures")
        let pictures = FilePictures(folder: folder)
        let (file, url) = try photo()
        var fetched = 0
        let load: @MainActor (FileToView) async -> URL? = { _ in fetched += 1; return url }
        XCTAssertNil(pictures.known(file, on: "one"))
        let made = await pictures.picture(of: file, on: "one", load: load)
        XCTAssertLessThanOrEqual(try XCTUnwrap(made).size.width, 300)
        XCTAssertNotNil(pictures.known(file, on: "one"))
        XCTAssertNil(pictures.known(file, on: "two"), "the same id on another instance is another file")
        _ = await pictures.picture(of: file, on: "two", load: load)
        XCTAssertEqual(fetched, 2)

        let later = FilePictures(folder: folder)
        let kept = await later.picture(of: file, on: "one", load: load)
        XCTAssertNotNil(kept)
        XCTAssertEqual(fetched, 2, "kept on the phone")

        for odd in ["", ".", "..", "/"] { later.forget(instanceId: odd) }
        later.forget(instanceId: "one")
        XCTAssertNil(later.known(file, on: "one"))
        _ = await later.picture(of: file, on: "two", load: load)
        XCTAssertEqual(fetched, 2, "another instance's stay")
        _ = await later.picture(of: file, on: "one", load: load)
        XCTAssertEqual(fetched, 3)
    }

    func testAPictureThatCantBeMadeIsntTriedAgainAndAgain() async throws {
        let folder = root.appendingPathComponent("pictures")
        let broken = root.appendingPathComponent("broken.stl")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("not a model".utf8).write(to: broken)
        let file = FileToView(id: "chat-b", name: "broken.stl", mime: "model/stl", size: 11)
        var fetched = 0
        for pictures in [FilePictures(folder: folder), FilePictures(folder: folder)] {
            for _ in 0..<2 {
                let none = await pictures.picture(of: file, on: "one") { _ in fetched += 1; return broken }
                XCTAssertNil(none)
            }
        }
        XCTAssertEqual(fetched, 1, "also not after the app was opened again")

        // A file that isn't here yet is another matter: it's asked for again.
        let (later, url) = try photo("later.png")
        let pictures = FilePictures(folder: folder)
        let notNow = await pictures.picture(of: later, on: "one") { _ in nil }
        XCTAssertNil(notNow)
        let now = await pictures.picture(of: later, on: "one") { _ in url }
        XCTAssertNotNil(now)
    }

    /// iOS draws nothing in the background: such a picture would be blank, and kept.
    func testNoPictureIsKeptThatWasMadeWhileTheAppWasAway() async throws {
        let folder = root.appendingPathComponent("pictures")
        let (file, url) = try photo()
        var looks = 0
        let leaves = FilePictures(folder: folder) { looks += 1; return looks > 1 }  // away once it's being made
        let none = await leaves.picture(of: file, on: "one") { _ in url }
        XCTAssertNil(none)
        XCTAssertEqual(looks, 2)
        XCTAssertNil(leaves.known(file, on: "one"))

        looks = 0
        let center = NotificationCenter()  // its own: iOS empties every cache in the app when it hears this
        let returns = FilePictures(folder: folder, center: center) {  // away and back before it's done
            looks += 1
            if looks == 2 { center.post(name: UIApplication.didEnterBackgroundNotification, object: nil) }
            return false
        }
        let neither = await returns.picture(of: file, on: "one") { _ in url }
        XCTAssertNil(neither)
        let now = await returns.picture(of: file, on: "one") { _ in url }
        XCTAssertNotNil(now, "made at the next look, not after a day")
    }

    func testPicturesAreMadeOneAtATimeAndSkippedOnceOutOfSight() async throws {
        let pictures = FilePictures(folder: root.appendingPathComponent("pictures"))
        let (a, url) = try photo("a.png")
        let files = [a] + ["b", "c", "d"].map { FileToView(id: $0, name: "\($0).png", mime: "image/png", size: a.size) }
        var going = 0, most = 0, fetched: [String] = []
        let load: @MainActor (FileToView) async -> URL? = { file in
            fetched.append(file.id)
            going += 1
            most = max(most, going)
            try? await Task.sleep(nanoseconds: 100_000_000)
            going -= 1
            return url
        }
        let rows = files.map { file in Task { await pictures.picture(of: file, on: "one", load: load) } }
        let began = await waitUntil { !fetched.isEmpty }
        XCTAssertTrue(began)
        rows[2].cancel()
        var made: [Bool] = []
        for row in rows { made.append(await row.value != nil) }
        XCTAssertEqual(made, [true, true, false, true])
        XCTAssertEqual(most, 1)
        XCTAssertFalse(fetched.contains("c"), "scrolled past: not fetched")
    }

    func testA3DModelGetsAPicture() async throws {
        let corners: [[Float]] = [[0, 0, 0], [10, 0, 0], [0, 10, 0], [0, 0, 10]]
        let sides = [[0, 2, 1], [0, 1, 3], [0, 3, 2], [1, 2, 3]]
        var text = "solid tip\n"
        for side in sides {
            text += "facet normal 0 0 0\nouter loop\n"
            for corner in side { text += "vertex \(corners[corner][0]) \(corners[corner][1]) \(corners[corner][2])\n" }
            text += "endloop\nendfacet\n"
        }
        text += "endsolid tip\n"
        let url = root.appendingPathComponent("tip.stl")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        let file = FileToView(id: "chat-tip", name: "tip.stl", mime: "model/stl", size: text.utf8.count)
        let made = await FilePictures(folder: root.appendingPathComponent("pictures")).picture(of: file, on: "one") { _ in url }
        XCTAssertNotNil(made)
    }
}
