import SwiftUI
import QuickLook
import UniformTypeIdentifiers

// One way to open a file, wherever it is (docs/file-viewer.md): what opens it, what it's called in plain words, and
// the full-screen frame around it. The iPhone's own preview keeps what it does well; Lekora shows the rest.

/// Which viewer opens a file (docs/file-viewer.md).
enum FileOpening: Equatable {
    /// The iPhone's own preview: photos, PDFs, Office files, video, audio.
    case iPhone
    /// Lekora's viewer.
    case model
    /// An artifact kind (html, markdown, svg, mermaid, code, text) and its language, or "table" (CSV).
    case page(kind: String, language: String?)
    /// Nobody can show it: what it is, in plain words, and Share.
    case none

    /// By its name (an unknown ending is `none` until its content is on the phone: `FileKind.settled`).
    static func of(name: String, mime: String) -> FileOpening { FileKind.of(name: name, mime: mime).opening }
}

/// What a file is, in plain words: "3D model", "PDF", "Python code", "CAD file (STEP)".
enum FileWords {
    static func kind(name: String, mime: String) -> String { FileKind.of(name: name, mime: mime).words }

    /// While it's on its way: "Fetching 12 MB…".
    static func fetching(_ size: Int) -> String { size > 0 ? "Fetching \(Self.size(size))…" : "Fetching…" }

    static func size(_ bytes: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }

    /// Nobody can show it: what to do instead.
    static func cannotShow(_ kind: FileKind) -> String {
        "Your iPhone and Lekora can't show this kind of file. " +
            (kind.ask.map { "Ask your agent for \($0) here." } ?? "Share it to an app or a computer that can open it.")
    }
}

// MARK: - What a file is

/// What Lekora knows about a file from its name.
struct FileKind: Equatable {
    var opening: FileOpening
    var words: String
    /// What to ask the agent for when nobody can show it: "an STL or 3MF copy to see it" (here).
    var ask: String?
    /// Its name alone doesn't say it: its content does, once it's on the phone.
    var unsure = false
    /// The iPhone's preview shows it as it is, though it's readable text: RTF.
    var isText = false
    /// What it is when the iPhone shows it although its name said something else: a ".ts" can be a video.
    var onIPhone: String?

    static let unknown = FileKind(opening: .none, words: "File", ask: "a PDF copy to see it", unsure: true)

    static func of(name: String, mime: String) -> FileKind { byName(fullName(name, mime: mime)) ?? unknown }

    /// The ending decides: the agent's machine often sends a wrong or generic type. Only a name without an ending
    /// we know gets one from the type, so the iPhone and the model reader know what it is too.
    static func fullName(_ name: String, mime: String) -> String {
        guard byName(name) == nil, let ending = ending(for: mime) else { return name }
        return "\(name.isEmpty ? "File" : name).\(ending)"
    }

    private static func byName(_ name: String) -> FileKind? {
        let last = (name as NSString).lastPathComponent.lowercased()
        let ext = (last as NSString).pathExtension
        if ModelReader.extensions.contains(ext) { return FileKind(opening: .model, words: "3D model") }
        if let kind = known[ext] { return kind }
        // Files that go by their whole name.
        if ["dockerfile", "containerfile"].contains(last) || last.hasPrefix("dockerfile.") { return code("dockerfile", "Dockerfile") }
        if ["makefile", "gnumakefile"].contains(last) { return code("makefile", "Makefile") }
        if ["gemfile", "rakefile", "podfile"].contains(last) { return code("ruby", "Ruby code") }
        if last == "jenkinsfile" { return code("groovy", "Groovy code") }
        return nil
    }

    private static func ending(for mime: String) -> String? {
        let type = (mime.split(separator: ";").first ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        if let ending = endings[type] { return ending }
        if let ending = UTType(mimeType: type)?.preferredFilenameExtension?.lowercased(), byName("x.\(ending)") != nil { return ending }
        return type.hasPrefix("text/") ? "txt" : nil
    }

    /// Types iOS has no ending for.
    private static let endings: [String: String] = [
        "model/stl": "stl", "model/x.stl-binary": "stl", "model/x.stl-ascii": "stl", "application/sla": "stl",
        "application/x-stl": "stl", "application/vnd.ms-pki.stl": "stl", "application/x-navistyle": "stl",
        "model/3mf": "3mf", "application/vnd.ms-package.3dmanufacturing-3dmodel+xml": "3mf",
        "model/obj": "obj", "model/ply": "ply", "application/ply": "ply", "application/x-ply": "ply",
        "model/gltf-binary": "glb", "model/gltf+json": "gltf", "model/vnd.usdz+zip": "usdz",
        "model/step": "step", "application/step": "step", "model/iges": "igs", "application/iges": "igs",
        "application/vnd.apple.pages": "pages", "application/vnd.apple.numbers": "numbers", "application/vnd.apple.keynote": "key",
        "application/javascript": "js", "text/javascript": "js", "application/x-javascript": "js", "application/typescript": "ts",
        "text/x-python": "py", "application/x-python-code": "py", "application/x-sh": "sh", "text/x-shellscript": "sh",
        "application/yaml": "yaml", "application/x-yaml": "yaml", "text/yaml": "yaml", "text/x-yaml": "yaml",
        "application/toml": "toml", "application/sql": "sql", "application/x-ndjson": "ndjson", "text/x-diff": "diff",
        "application/csv": "csv", "text/tab-separated-values": "tsv", "application/xhtml+xml": "html", "text/markdown": "md", "text/x-markdown": "md", "text/vnd.mermaid": "mmd",
        "application/gzip": "gz", "application/x-gzip": "gz", "application/x-tar": "tar", "application/x-7z-compressed": "7z",
        "application/vnd.rar": "rar", "application/x-rar-compressed": "rar",
    ]

    private static func code(_ language: String?, _ words: String) -> FileKind {
        FileKind(opening: .page(kind: "code", language: language), words: words)
    }

    /// Every ending we know, without its dot.
    private static let known: [String: FileKind] = {
        var all: [String: FileKind] = [:]
        func add(_ endings: String, _ kind: (String) -> FileKind) {
            for ending in endings.split(separator: " ").map(String.init) { all[ending] = kind(ending) }
        }
        func iPhone(_ endings: String, _ words: String) { add(endings) { _ in FileKind(opening: .iPhone, words: words) } }
        func page(_ endings: String, _ kind: String, _ words: String) {
            add(endings) { _ in FileKind(opening: .page(kind: kind, language: nil), words: words) }
        }
        func code(_ endings: String, _ language: String, _ words: String? = nil) {
            let words = words ?? "\(CodeHighlighter.displayName(language) ?? "") code"
            add(endings) { _ in Self.code(language, words) }
        }
        /// `words` with the ending after it: "CAD file (STEP)".
        func nobody(_ endings: String, _ words: String, ask: String?) {
            add(endings) { FileKind(opening: .none, words: "\(words) (\($0.uppercased()))", ask: ask) }
        }
        /// We know what it is, but not whether this iPhone can show it.
        func perhaps(_ endings: String, _ words: String, ask: String) {
            add(endings) { _ in FileKind(opening: .none, words: words, ask: ask, unsure: true) }
        }

        iPhone("jpg jpeg jpe png heic heif gif webp tif tiff bmp avif dng", "Photo")
        iPhone("pdf", "PDF")
        iPhone("doc docx docm dotx", "Word document")
        iPhone("xls xlsx xlsm numbers", "Spreadsheet")
        iPhone("ppt pptx pps ppsx", "Presentation")
        iPhone("key", "Presentation")
        iPhone("pages", "Document")
        add("rtf") { _ in FileKind(opening: .iPhone, words: "Document", isText: true) }
        iPhone("mp4 m4v mov 3gp", "Video")
        iPhone("mp3 m4a m4b aac wav aif aiff caf flac", "Audio")
        iPhone("usdz reality", "3D model")

        page("csv tsv", "table", "Spreadsheet")  // the iPhone's preview shows a tiny one in a corner
        page("html htm xhtml", "html", "Web page")
        page("md markdown mdown mkd", "markdown", "Document")
        page("svg", "svg", "Image")
        page("mmd mermaid", "mermaid", "Diagram")
        page("txt text rst adoc nfo", "text", "Text")
        page("log", "text", "Log")

        code("py pyw pyi", "python")
        code("js mjs cjs jsx", "javascript")
        code("cts tsx", "typescript")
        add("ts mts") { _ in  // also what some cameras call their videos
            FileKind(opening: .page(kind: "code", language: "typescript"), words: "TypeScript code", unsure: true,
                     onIPhone: "Video")
        }
        code("swift", "swift"); code("java", "java"); code("kt kts", "kotlin"); code("go", "go"); code("rs", "rust")
        code("c h", "c"); code("cpp cc cxx hpp hh hxx ino", "cpp"); code("m mm", "objc"); code("cs", "csharp")
        code("rb", "ruby"); code("php", "php"); code("dart", "dart"); code("scala", "scala"); code("groovy gradle", "groovy")
        code("lua", "lua"); code("r", "r"); code("pl pm", "perl"); code("sql", "sql"); code("css", "css"); code("scss sass less", "scss")
        code("graphql gql", "graphql"); code("tf hcl", "hcl", "Terraform code")
        code("sh bash zsh fish command", "bash", "Shell script"); code("ps1 psm1", "powershell", "PowerShell script")
        code("json jsonl ndjson json5 jsonc geojson ipynb", "json", "JSON data"); code("yaml yml", "yaml", "YAML data")
        code("xml plist xsd xsl xslt rss atom gpx kml", "xml", "XML data")
        code("toml", "toml", "Settings"); code("ini cfg conf env properties", "ini", "Settings")
        code("diff patch", "diff", "List of changes"); code("dockerfile", "dockerfile", "Dockerfile"); code("mk", "makefile", "Makefile")
        // Close enough to JavaScript for the colours: function, let, for, if, // and /* */.
        code("scad", "javascript", "OpenSCAD code")
        // Lines that only make sense whole and lined up; no colours.
        code("gcode gco", "text", "3D printing instructions")

        let model = "an STL or 3MF copy to see it"
        // STEP and IGES open in the 3D viewer (`CADReader`); other CAD programs' own files don't.
        add("step stp") { _ in FileKind(opening: .model, words: "CAD file (STEP)") }
        add("iges igs") { _ in FileKind(opening: .model, words: "CAD file (IGES)") }
        nobody("sldprt sldasm f3d f3z ipt iam catpart catproduct x_t x_b 3dm brep fcstd skp", "CAD file", ask: model)
        nobody("fbx blend dae 3ds c4d amf x3d wrl", "3D file", ask: model)
        nobody("dwg dxf slddrw", "CAD drawing", ask: "a PDF copy to see it")
        add("zip") { _ in FileKind(opening: .none, words: "Zip archive", ask: "the files inside it to see them") }
        nobody("tar gz tgz bz2 xz zst 7z rar", "Archive", ask: "the files inside it to see them")
        nobody("ttf otf ttc woff woff2 eot", "Font", ask: "a PDF with its letters to see it")
        nobody("exe msi dmg pkg deb rpm apk ipa iso", "App or installer", ask: nil)
        nobody("sqlite sqlite3 db", "Database", ask: "a spreadsheet copy to see it")
        nobody("epub mobi azw3", "Book", ask: "a PDF copy to see it")

        perhaps("webm mkv avi wmv flv mpg mpeg", "Video", ask: "an MP4 copy to play it")
        perhaps("ogg oga opus wma amr", "Audio", ask: "an M4A copy to play it")
        perhaps("ico icns jxl cr2 cr3 nef arw raf psd", "Photo", ask: "a JPEG copy to see it")
        // A Graphviz diagram's text, or an old Word template.
        add("dot") { _ in FileKind(opening: .none, words: "File", ask: "a PDF copy to see it", unsure: true, onIPhone: "Word document") }
        perhaps("ai eps sketch", "Design file", ask: "a PDF copy to see it")
        return all
    }()

    /// Who opens it, now that it's on the phone: a wrong or unknown ending never ends in a blank screen.
    /// - Parameters: start: its first bytes. more: there are more after them. previews: the iPhone says it can show it
    ///   (it goes by the ending alone, whatever is in the file).
    func settled(start: Data, more: Bool, previews: () -> Bool) -> FileOpening {
        let text = FileOpening.page(kind: "text", language: nil)
        // Only what's surely text: an old letter from another alphabet is no reason to show a program's bytes.
        let words = FileText.decode(start, more: more, anyway: false)
        switch opening {
        case .model:
            return .model  // its reader says what's wrong with it
        case .page:
            guard let words = words ?? FileText.decode(start, more: more, anyway: true) else { return unsure && previews() ? .iPhone : .none }
            guard case .page("table", _) = opening else { return opening }
            if Self.isWebPage(words) { return .page(kind: "html", language: nil) }
            return FileTable.separator(in: words, more: more) == nil ? text : opening
        case .iPhone:
            // Not what its ending says: an error page saved as report.pdf, notes called brief.docx, a secret key in
            // server.key. The preview would stay blank.
            if let words, !isText, !Self.isDocument(words) { return Self.isWebPage(words) ? .page(kind: "html", language: nil) : text }
            return previews() ? .iPhone : words != nil ? text : .none
        case .none:
            guard unsure else { return .none }
            return words != nil ? text : previews() ? .iPhone : .none
        }
    }

    /// PDF and RTF can be all readable letters, and Word files are sometimes RTF inside.
    private static func isDocument(_ words: String) -> Bool {
        let start = words.prefix(64).drop(while: \.isWhitespace)
        return start.hasPrefix("%PDF") || start.hasPrefix("{\\rtf")
    }

    private static func isWebPage(_ words: String) -> Bool {
        let start = words.prefix(2_000).drop(while: \.isWhitespace).lowercased()
        if start.hasPrefix("<!doctype html") || start.hasPrefix("<html") { return true }
        return (start.hasPrefix("<?xml") || start.hasPrefix("<!--")) && start.contains("<html")
    }
}

// MARK: - On the phone

/// A file that can be shown now.
struct FileReady: Equatable {
    /// As it was opened: its own name.
    let file: FileToView
    /// Its name with the ending it should have had, for the iPhone's preview and the model reader.
    let fullName: String
    let opening: FileOpening
    /// nil: not fetched, nobody can show it anyway (Share fetches it).
    let url: URL?
    var empty = false

    /// Nobody can show it: its page has its own Share, so the bar at the bottom has none.
    var cannotShow: Bool { opening == FileOpening.none && !empty }

    /// What the title says it is: what's shown, when that isn't what its name says.
    var words: String {
        let kind = FileKind.of(name: file.name, mime: file.mime)
        if empty || opening == kind.opening { return kind.words }
        switch opening {
        case .page(let page, let language): return ArtifactRendering.kindName(page, language: language)
        case .iPhone: return kind.onIPhone ?? kind.words
        case .model: return kind.words
        case .none:
            // Should have been text and isn't: nobody knows what it is. A photo the iPhone can't show is still a photo.
            if case .page = kind.opening { return FileKind.unknown.words }
            return kind.words
        }
    }

    /// Looks at the file's first bytes, away from the main thread.
    @MainActor
    static func look(at url: URL, as file: FileToView, previews: @MainActor (URL) -> Bool) async throws -> FileReady {
        let kind = FileKind.of(name: file.name, mime: file.mime)
        let fullName = FileKind.fullName(file.name, mime: file.mime)
        let (start, size, named) = try await Task.detached(priority: .userInitiated) {
            try FileCopies.check(url)
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let start = try handle.read(upToCount: 262_144) ?? Data()
            let size = Int(try handle.seekToEnd())
            // The iPhone goes by the ending alone.
            let sameEnding = url.pathExtension.lowercased() == (fullName as NSString).pathExtension.lowercased()
            return (start, size, sameEnding ? url : try FileCopies.named(fullName, of: url, id: file.id))
        }.value
        if size == 0 { return FileReady(file: file, fullName: fullName, opening: .none, url: url, empty: true) }
        let opening = kind.settled(start: start, more: size > start.count, previews: { previews(named) })
        return FileReady(file: file, fullName: fullName, opening: opening, url: named)
    }
}

/// A file under another name: the iPhone's preview and the share sheet go by the file's own name on the phone.
enum FileCopies {
    struct Gone: LocalizedError, Equatable {
        var errorDescription: String? { "The file isn't on this iPhone any more." }
    }

    /// iOS clears temporary files when it needs the room.
    static func check(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { throw Gone() }
    }

    static func named(_ name: String, of url: URL, id: String,
                      in folder: URL = FileManager.default.temporaryDirectory.appendingPathComponent("FilesToView", isDirectory: true)) throws -> URL {
        try check(url)
        let name = safe(name)
        if url.lastPathComponent == name { return url }
        let home = folder.appendingPathComponent(FilePage.home(id), isDirectory: true)
        let copy = home.appendingPathComponent(name)
        let size = { (url: URL) in try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize }
        if let there = size(copy), there == size(url) { return copy }  // it may be on screen: leave it be
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: copy)
        try FileManager.default.copyItem(at: url, to: copy)  // both share the bytes on the iPhone's disk
        return copy
    }

    /// A name from another machine, as one file name here.
    static func safe(_ name: String) -> String {
        let last = (name as NSString).lastPathComponent.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "\0", with: "")
        return ["", ".", ".."].contains(last) ? "File" : last
    }
}

/// Why a file couldn't be fetched.
struct FileTrouble: Equatable {
    let words: String
    /// The instance can't be reached: it's tried again by itself.
    let offline: Bool

    init(_ error: Error) {
        if let refusal = error as? HostError {
            offline = refusal.code == "DISCONNECTED"
            words = refusal.code == "INVALID_MESSAGE" ? "Update the Lekora plugin on your Hermes instance to do that." : refusal.reason
        } else if [NSURLErrorDomain, NSPOSIXErrorDomain].contains((error as NSError).domain) {
            offline = true
            words = "The connection to the Hermes instance was lost."
        } else {
            offline = false
            words = error is CancellationError ? "It stopped on the way." : error.localizedDescription
        }
    }
}

/// Which of the files next to each other is shown.
struct FileSteps: Equatable {
    private(set) var index: Int
    let count: Int

    init(_ files: [FileToView], first: String) {
        index = files.firstIndex { $0.id == first } ?? 0
        count = files.count
    }

    var words: String { "\(index + 1) of \(count)" }
    var isFirst: Bool { index <= 0 }
    var isLast: Bool { index >= count - 1 }
    mutating func back() { if !isFirst { index -= 1 } }
    mutating func next() { if !isLast { index += 1 } }
}

// MARK: - Opening

/// What setting the binding does (docs/file-viewer.md): the iPhone's kinds are fetched first, with nothing over the
/// page, then shown in its own preview; everything else opens Lekora's frame at once, which fetches inside.
@MainActor
final class FileOpener: ObservableObject {
    /// In the iPhone's preview.
    @Published var preview: URL?
    /// In Lekora's frame.
    @Published var framed: FilesToView?
    @Published var failure: Failure?

    struct Failure {
        let files: FilesToView
        let name: String
        let words: String
    }

    private let previews: @MainActor (URL) -> Bool
    private var fetching: Task<Void, Never>?
    /// Makes the binding nil.
    private var close: () -> Void = {}

    init(previews: @escaping @MainActor (URL) -> Bool) { self.previews = previews }

    /// The binding changed: open these, or close what's open (nil).
    func open(_ files: FilesToView?, close: @escaping () -> Void) {
        fetching?.cancel()
        fetching = nil
        self.close = close
        preview = nil
        guard let files else { return framed = nil }
        guard let file = files.files.first(where: { $0.id == files.first }) ?? files.files.first else {
            framed = nil
            return close()
        }
        guard FileOpening.of(name: file.name, mime: file.mime) == .iPhone else { return framed = files }
        framed = nil
        fetching = Task { [previews] in
            do {
                let url = try await files.load(file)
                guard !Task.isCancelled else { return }
                let ready = try await FileReady.look(at: url, as: file, previews: previews)
                guard !Task.isCancelled else { return }
                fetching = nil
                // Not what its name says (or empty): the frame says what it is instead of a blank preview.
                if ready.opening == .iPhone { preview = ready.url } else { framed = files }
            } catch {
                guard !Task.isCancelled else { return }
                fetching = nil
                failure = Failure(files: files, name: file.name, words: FileTrouble(error).words)
                self.close()
            }
        }
    }

    /// The preview or the frame went away.
    func closed() {
        if preview == nil, framed == nil, fetching == nil { close() }
    }

    /// The page behind went away while a file was still on its way: it doesn't open over another page.
    func left() {
        guard let running = fetching else { return }
        running.cancel()
        fetching = nil
        close()
    }
}

extension View {
    /// Opens files the same way everywhere. Set it to open one; it becomes nil when it's closed.
    func fileViewer(_ opened: Binding<FilesToView?>) -> some View {
        #if os(iOS)
        modifier(FileViewing(opened: opened))
        #else
        self
        #endif
    }
}

#if os(iOS)
private struct FileViewing: ViewModifier {
    @Binding var opened: FilesToView?
    @StateObject private var opener = FileOpener { QLPreviewController.canPreview($0 as NSURL) }

    func body(content: Content) -> some View {
        content
            .quickLookPreview($opener.preview)
            .fullScreenCover(item: $opener.framed) { FileViewer(files: $0) }
            .alert("Couldn't open \(opener.failure?.name ?? "the file")",
                   isPresented: Binding(get: { opener.failure != nil }, set: { if !$0 { opener.failure = nil } }),
                   presenting: opener.failure) { failure in
                Button("Try Again") { opened = failure.files }
                Button("Cancel", role: .cancel) {}
            } message: { Text($0.words) }
            .onChange(of: opened?.id, initial: true) { opener.open(opened) { opened = nil } }
            .onChange(of: opener.preview) { _, now in if now == nil { opener.closed() } }
            .onChange(of: opener.framed?.id) { _, now in if now == nil { opener.closed() } }
            .onDisappear { opener.left() }
    }
}

// MARK: - The frame

/// The full-screen frame around a file, the twin of `ArtifactViewer`: Done, its name and what it is, "…" where a page
/// has options, and at the bottom Share and ‹ 1 of 2 ›.
struct FileViewer: View {
    let files: FilesToView

    @Environment(\.dismiss) private var dismiss
    @State private var steps: FileSteps
    @State private var shown: FileReady?
    @State private var trouble: FileTrouble?
    /// It's taking long enough to say so.
    @State private var waiting = false
    @State private var tries = 0
    /// A page's own text instead of the page.
    @State private var source = false
    /// The same choices as for artifacts.
    @AppStorage("artifactWrapLines") private var wrapLines = false
    @AppStorage("artifactCodeSize") private var codeSize = 13
    @State private var sharing: SharedCopy?
    @State private var preparing: Task<Void, Never>?
    @State private var toast: LKToast?

    init(files: FilesToView) {
        self.files = files
        _steps = State(initialValue: FileSteps(files.files, first: files.first))
    }

    private struct SharedCopy: Identifiable {
        let url: URL
        var id: String { url.path }
    }

    private struct Fetch: Equatable {
        let id: String
        let tries: Int
    }

    private var file: FileToView { files.files[steps.index] }
    /// The one shown is the one the title names (the last one stays until the next is there).
    private var ready: FileReady? { shown?.file.id == file.id ? shown : nil }
    private var options: FilePage.Options {
        guard let ready, case .page(let kind, _) = ready.opening else { return FilePage.Options() }
        return FilePage.options(kind: kind, source: source)
    }

    var body: some View {
        NavigationStack {
            // What's shown ends where the bars begin, so its last lines are never under them.
            ZStack {
                LK.Canvas.page.ignoresSafeArea()
                content
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .lkToast($toast)
            .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .navigationTitle(file.name)
            .navigationSubtitle(ready?.words ?? FileWords.kind(name: file.name, mime: file.mime))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
            .sheet(item: $sharing) { ShareSheet(url: $0.url).presentationDetents([.medium, .large]) }
            .task(id: Fetch(id: file.id, tries: tries)) { await load() }
            .onDisappear { preparing?.cancel() }
        }
    }

    // MARK: - What's shown

    @ViewBuilder
    private var content: some View {
        if let trouble {
            LKPage {
                if trouble.offline {
                    LKEmpty.notConnected("This file is", nil)
                } else {
                    LKEmpty.failed("Couldn't Open It", trouble.words) { tries += 1 }
                }
            }
        } else if let shown {
            shownFile(shown).id(shown.file.id)
        } else if waiting {
            LKPage { LKLoading(FileWords.fetching(file.size)) }
        }
    }

    @ViewBuilder
    private func shownFile(_ ready: FileReady) -> some View {
        if ready.empty {
            LKPage { LKEmpty("Nothing in It", "This file is empty.", symbol: "doc") }
        } else if let url = ready.url {
            switch ready.opening {
            case .iPhone:
                IPhonePreview(url: url).modifier(BusyAtFirst())
            case .model:
                ModelViewer(file: FileToView(id: ready.file.id, name: ready.fullName, mime: ready.file.mime, size: ready.file.size), url: url)
            case .page(let kind, let language):
                FilePageView(file: ready.file, url: url, kind: kind, language: language, source: source)
            case .none:
                cannotShow(ready)
            }
        } else {
            cannotShow(ready)
        }
    }

    /// Nobody can show it: what it is, and what to do.
    private func cannotShow(_ ready: FileReady) -> some View {
        LKPage {
            VStack(spacing: LK.Spacing.sm) {
                Image(systemName: LKFileText.symbol(name: ready.fullName, mime: ready.file.mime))
                    .font(.largeTitle).foregroundStyle(LK.Palette.accent).accessibilityHidden(true)
                Text(ready.words).font(LK.Typography.headline).multilineTextAlignment(.center)
                if ready.file.size > 0 {
                    Text(LKFileText.size(ready.file.size)).font(LK.Typography.subheadline).foregroundStyle(LK.Palette.quietText)
                }
                Text(FileWords.cannotShow(FileKind.of(name: ready.file.name, mime: ready.file.mime)))
                    .font(LK.Typography.subheadline).foregroundStyle(LK.Palette.quietText).multilineTextAlignment(.center)
                LKPillButton(preparing == nil ? "Share" : FileWords.fetching(ready.file.size), filled: true) { share() }
                    .disabled(preparing != nil)
                    .padding(.top, LK.Spacing.xs)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, LK.Spacing.xxl)
            .padding(.horizontal, LK.Spacing.lg)
        }
    }

    // MARK: - The bars

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) {
            Button("Done") { dismiss() }
        }
        if options != FilePage.Options() {
            ToolbarItem(placement: .navigation) {
                Menu {
                    if options.source {
                        Toggle("Show Source", systemImage: "chevron.left.forwardslash.chevron.right", isOn: $source)
                    }
                    Section {
                        if options.wrap {
                            Toggle("Wrap Long Lines", systemImage: "text.word.spacing", isOn: $wrapLines)
                        }
                        if options.size {
                            Button("Larger Text", systemImage: "textformat.size.larger") { codeSize = min(codeSize + 1, 24) }
                            Button("Smaller Text", systemImage: "textformat.size.smaller") { codeSize = max(codeSize - 1, 9) }
                        }
                    }
                } label: { Label("More", systemImage: "ellipsis") }
            }
        }
    }

    @ViewBuilder
    private var bottomBar: some View {
        let sharesAbove = ready?.cannotShow == true
        if !sharesAbove || steps.count > 1 {
            HStack(spacing: 0) {
                if !sharesAbove { shareButton }
                Spacer(minLength: 6)
                if steps.count > 1 { stepper }
            }
            .buttonStyle(.plain)
            .dynamicTypeSize(...DynamicTypeSize.xLarge)  // like the system's bars
            .padding(.horizontal, LK.Spacing.md)
            .padding(.top, 6)
            .padding(.bottom, LK.Spacing.xs)
        }
    }

    private var shareButton: some View {
        Button { share() } label: {
            Group {
                if preparing == nil {
                    Image(systemName: "square.and.arrow.up").font(.body.weight(.medium))
                        .foregroundStyle(ready == nil ? AnyShapeStyle(.tertiary) : AnyShapeStyle(LK.Palette.accent))
                } else {
                    ProgressView()
                }
            }
            .frame(width: 46, height: 46)
            .contentShape(Circle())
        }
        .glassEffect(LK.Glass.control, in: Circle())
        .disabled(ready == nil || preparing != nil)
        .accessibilityLabel("Share")
    }

    private var stepper: some View {
        HStack(spacing: 0) {
            step("Previous File", "chevron.left", off: steps.isFirst) { $0.back() }
            Text(steps.words)
                .font(LK.Typography.subheadline.weight(.semibold))
                .monospacedDigit()
                .frame(minWidth: 46, minHeight: 46)
                .accessibilityLabel("File \(steps.words)")
            step("Next File", "chevron.right", off: steps.isLast) { $0.next() }
        }
        .fixedSize()
        .glassEffect(LK.Glass.control, in: Capsule())
    }

    private func step(_ title: String, _ symbol: String, off: Bool, to: @escaping (inout FileSteps) -> Void) -> some View {
        Button {
            preparing?.cancel()
            preparing = nil
            to(&steps)
            LKSpoken.now("\(file.name), \(steps.words)")
        } label: {
            Image(systemName: symbol).font(.body.weight(.semibold))
                .foregroundStyle(off ? AnyShapeStyle(.tertiary) : AnyShapeStyle(LK.Palette.accent))
                .frame(width: 44, height: 46)
                .contentShape(Rectangle())
        }
        .disabled(off)
        .accessibilityLabel(title)
    }

    // MARK: - Fetching and sharing

    /// The file before it stays until this one is there, or until it takes long enough to say so: no flash between them.
    private func load() async {
        let file = file
        guard shown?.file.id != file.id else { return trouble = nil }  // back from a sheet, or back to the one still there
        if trouble != nil {
            trouble = nil
            shown = nil
        }
        let kind = FileKind.of(name: file.name, mime: file.mime)
        if kind.opening == FileOpening.none, !kind.unsure {
            return show(FileReady(file: file, fullName: file.name, opening: .none, url: nil))
        }
        let slow = Task {
            try? await Task.sleep(for: .milliseconds(300))
            // Fetching may go on after stepping away: then this isn't about what's on screen any more.
            guard !Task.isCancelled, self.file.id == file.id else { return }
            shown = nil
            waiting = true
        }
        defer { slow.cancel() }
        while !Task.isCancelled {
            do {
                let url = try await files.load(file)
                guard !Task.isCancelled else { return }
                let ready = try await FileReady.look(at: url, as: file) { QLPreviewController.canPreview($0 as NSURL) }
                guard !Task.isCancelled else { return }
                return show(ready)
            } catch {
                guard !Task.isCancelled else { return }
                slow.cancel()
                shown = nil
                trouble = FileTrouble(error)
                // Not connected: it shows by itself once Lekora is.
                guard trouble?.offline == true else { return }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func show(_ ready: FileReady) {
        waiting = false
        trouble = nil
        source = false
        shown = ready
    }

    /// The file itself, under its own name.
    private func share() {
        guard let ready, preparing == nil else { return }
        preparing = Task {
            do {
                let url: URL
                if let here = ready.url, FileManager.default.fileExists(atPath: here.path) {
                    url = here
                } else {
                    url = try await files.load(ready.file)  // not fetched yet, or cleared by iOS since
                }
                let (name, id) = (ready.file.name, ready.file.id)
                let named = try await Task.detached { try FileCopies.named(name, of: url, id: id) }.value
                guard !Task.isCancelled else { return }
                sharing = SharedCopy(url: named)
            } catch {
                guard !Task.isCancelled else { return }
                toast = LKToast(text: "Couldn't share it: \(FileTrouble(error).words)")
            }
            preparing = nil
        }
    }
}

/// The iPhone's preview is white until it has drawn, and doesn't say when it has: busy for a moment, then it shows.
private struct BusyAtFirst: ViewModifier {
    @State private var busy = true

    func body(content: Content) -> some View {
        content
            .overlay {
                if busy {
                    ZStack {
                        LK.Canvas.page
                        ProgressView()
                    }
                    .transition(.opacity)
                }
            }
            .task {
                try? await Task.sleep(for: .milliseconds(600))
                withAnimation(.easeOut(duration: 0.2)) { busy = false }
            }
    }
}

/// The iPhone's own preview inside the frame, so stepping from a model to a photo never leaves it.
private struct IPhonePreview: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Item { Item(url) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}

    final class Item: NSObject, QLPreviewControllerDataSource {
        private let url: URL
        init(_ url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }
}
#endif
