import SwiftUI
import WebKit

/// Previews in artifact cards (docs/artifacts.md, "Previews"): web pages, images, diagrams and
/// components are drawn once, out of sight, and kept as a small picture per version; code,
/// documents and text show their first lines (sent with the card).
#if canImport(UIKit)
import UIKit

@MainActor
final class ArtifactPreviews: NSObject, WKNavigationDelegate {
    static let shared = ArtifactPreviews()
    /// The card's preview area is 300 × 140; a phone-width page drawn at that shape.
    static let size = CGSize(width: 390, height: 182)
    /// The pictures' name on disk. Changed when older ones can't be trusted: until p3, a drawing that never
    /// finished was kept as that version's picture for good.
    nonisolated private static let series = "p3-"
    nonisolated private static let excerptSeries = "e1-"

    /// Lets go of pictures under memory pressure and past about 64 MB; they're still on disk.
    private let memory: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()
    private enum Outcome { case picture(UIImage), none, skipped }
    private var running: [String: Task<Outcome, Never>] = [:]
    /// The cards waiting for each picture: a drawing whose turn comes when nobody waits any more is skipped.
    private var waiting: [String: Set<UUID>] = [:]
    /// Drawings that didn't get ready, and when: not tried again straight away.
    private var unready: [String: Date] = [:]
    private var busy = false
    private var loaded: CheckedContinuation<Void, Never>?
    private var opening: WKNavigation?
    /// The made-up address of the page being drawn.
    private var home: String?
    private var turn = 0
    private let folder: URL
    /// How often to look whether a drawing is ready (every 0.3 s).
    private let looks: Int

    init(folder: URL? = nil, looks: Int = 50) {
        self.folder = folder ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Lekora/previews", isDirectory: true)
        self.looks = looks
        super.init()
        for old in (try? FileManager.default.contentsOfDirectory(at: self.folder, includingPropertiesForKeys: nil)) ?? []
        where old.pathExtension == "png" && !old.lastPathComponent.hasPrefix(Self.series) {
            try? FileManager.default.removeItem(at: old)
        }
    }

    private lazy var webView: WKWebView = {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(origin: CGPoint(x: -4000, y: 0), size: Self.size), configuration: configuration)
        view.navigationDelegate = self
        view.isUserInteractionEnabled = false
        // Drawn from the very top: no room left for the status bar (pictures began with a blank strip).
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.scrollView.contentInset = .zero
        return view
    }()

    /// The picture, or nil when there isn't one now (not connected, or it didn't get ready): ask again later.
    func image(for card: ArtifactCard, gateway: GatewayClient, profileId: String) async -> UIImage? {
        let key = "\(Self.series)\(gateway.savedHost?.instanceId ?? "x")-\(card.artifact_id)-v\(card.version)"
        if let image = memory.object(forKey: key as NSString) { return image }
        let file = folder.appendingPathComponent(key + ".png")
        if let image = await Self.read(file) {
            remember(image, key)
            return image
        }
        if let image = memory.object(forKey: key as NSString) { return image }  // drawn while that was looked up
        if let since = unready[key], since.timeIntervalSinceNow > -60 { return nil }
        let me = UUID()
        waiting[key, default: []].insert(me)
        return await withTaskCancellationHandler {
            defer { leave(key, me) }
            var again = true
            while !Task.isCancelled {
                let joined = running[key]
                let task = joined ?? start(card, key: key, gateway: gateway, profileId: profileId, to: file)
                switch await task.value {
                case .picture(let image): return image
                case .none:
                    // Another card's try, perhaps from before the connection came back: one of its own.
                    guard joined != nil, again, unready[key] == nil else { return nil }
                    again = false
                case .skipped: continue  // skipped just before this card came: draw it after all
                }
            }
            return nil
        } onCancel: {
            Task { @MainActor in self.leave(key, me) }
        }
    }

    /// The instance was forgotten: its pictures and first lines go. Other instances' stay (in memory they're
    /// simply read from disk again).
    func forget(instanceId: String) {
        memory.removeAllObjects()
        excerpts.removeAllObjects()
        for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        where Self.isKept(file.lastPathComponent, for: instanceId) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Whether a file here is this instance's: its whole name is looked at, so an instance whose id only starts
    /// the same isn't touched.
    nonisolated static func isKept(_ name: String, for instanceId: String) -> Bool {
        for kind in [series, excerptSeries] where name.hasPrefix("\(kind)\(instanceId)-") {
            let rest = name.dropFirst(kind.count + instanceId.count + 1)
            return rest.range(of: #"^art_[^-]+-v[0-9]+\.(png|txt)$"#, options: .regularExpression) != nil
        }
        return false
    }

    /// Connected again: drawings that didn't get ready may do now.
    func tryAgain() { unready = [:] }

    private func leave(_ key: String, _ card: UUID) {
        waiting[key]?.remove(card)
        if waiting[key]?.isEmpty == true { waiting[key] = nil }
    }

    private func remember(_ image: UIImage, _ key: String) {
        memory.setObject(image, forKey: key as NSString,
                         cost: Int(image.size.width * image.scale * image.size.height * image.scale) * 4)
    }

    private func start(_ card: ArtifactCard, key: String, gateway: GatewayClient, profileId: String, to file: URL) -> Task<Outcome, Never> {
        let task = Task {
            let outcome = await draw(card, key: key, gateway: gateway, profileId: profileId, to: file)
            if case .picture(let image) = outcome { remember(image, key) }
            running[key] = nil
            return outcome
        }
        running[key] = task
        return task
    }

    // MARK: First lines (the artifacts list; cards in the chat get theirs from the plugin)

    private let excerpts: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 500
        return cache
    }()

    /// The first lines of code, a document or text, read from the artifact once per version and kept.
    func excerpt(for card: ArtifactCard, gateway: GatewayClient, profileId: String) async -> String? {
        if let sent = card.excerpt, !sent.isEmpty { return sent }
        let key = "\(Self.excerptSeries)\(gateway.savedHost?.instanceId ?? "x")-\(card.artifact_id)-v\(card.version)"
        if let known = excerpts.object(forKey: key as NSString) { return known as String }
        let file = folder.appendingPathComponent(key + ".txt")
        if let known = try? String(contentsOf: file, encoding: .utf8) {
            excerpts.setObject(known as NSString, forKey: key as NSString)
            return known
        }
        guard let detail = try? await gateway.artifact(card.artifact_id, version: card.version, in: profileId) else { return nil }
        let start = Self.firstLines(detail.content)
        guard gateway.savedHost != nil else { return start }  // forgotten meanwhile: nothing is kept
        excerpts.setObject(start as NSString, forKey: key as NSString)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? start.write(to: file, atomically: true, encoding: .utf8)
        return start
    }

    /// Enough for a small picture: a dozen lines, long ones cut.
    nonisolated static func firstLines(_ content: String) -> String {
        content.prefix(4000).replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
            .prefix(12).map { String($0.prefix(120)) }.joined(separator: "\n")
    }

    /// One at a time, in a web view kept out of sight (it must be in a window to draw).
    private func draw(_ card: ArtifactCard, key: String, gateway: GatewayClient, profileId: String, to file: URL) async -> Outcome {
        while busy {
            if waiting[key] == nil { return .skipped }
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        if waiting[key] == nil { return .skipped }
        busy = true
        defer { busy = false }
        guard let detail = try? await gateway.artifact(card.artifact_id, version: card.version, in: profileId) else { return .none }
        if webView.window == nil,
           let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.windows.first }).first {
            window.insertSubview(webView, at: 0)
        }
        await open(ArtifactRendering.html(kind: detail.kind, content: detail.content, language: detail.language, thumbnail: true),
                   base: URL(string: "https://\(card.artifact_id).artifact.lekora.invalid/"))
        let picture = await isReady(detail.kind) ? await snapshot() : nil
        await open("", base: nil)  // the page's scripts and memory go; it doesn't run on until the next one
        guard gateway.savedHost != nil else { return .none }  // forgotten meanwhile: nothing is kept
        guard let picture else {
            unready[key] = Date()
            return .none
        }
        await Self.write(picture, to: file, in: folder)
        return .picture(picture)
    }

    /// Reading and writing pictures away from the main thread, so a chat doesn't hitch as its cards come in.
    nonisolated private static func read(_ file: URL) async -> UIImage? {
        await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let data = try? Data(contentsOf: file), let image = UIImage(data: data) else { return nil }
            return image.preparingForDisplay() ?? image
        }.value
    }

    nonisolated private static func write(_ picture: UIImage, to file: URL, in folder: URL) async {
        await Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? picture.pngData()?.write(to: file)
        }.value
    }

    /// Until this page (not one before it) has loaded, at most 8 s.
    private func open(_ html: String, base: URL?) async {
        turn += 1
        let mine = turn
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            loaded = done
            home = base?.host
            opening = webView.loadHTMLString(html, baseURL: base)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                if self?.turn == mine { self?.finishLoading() }
            }
        }
    }

    /// Scripts, diagrams and components draw after the page loads: waits until they have (a diagram's drawing, a
    /// component's first screen), at most 15 s. False when they didn't, or a component stopped with an error.
    private func isReady(_ kind: String) async -> Bool {
        let ready: String
        var stopped: String?
        switch kind {
        case "mermaid": ready = "!!document.querySelector('.mermaid svg')"
        case "react":
            // Words alone count too: a component may draw only text.
            ready = "(r => !!r && (r.childElementCount > 0 || r.textContent.trim() !== ''))(document.getElementById('root'))"
            stopped = "!!(document.getElementById('lekora-error')||{}).textContent"
        default: ready = "document.readyState === 'complete'"
        }
        for _ in 0..<looks {
            if (try? await webView.evaluateJavaScript(ready)) as? Bool == true { return true }
            if let stopped, (try? await webView.evaluateJavaScript(stopped)) as? Bool == true { return false }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        return false
    }

    private func snapshot() async -> UIImage? {
        try? await Task.sleep(nanoseconds: 500_000_000)  // fonts, the last frame
        let configuration = WKSnapshotConfiguration()
        configuration.rect = CGRect(origin: .zero, size: Self.size)
        configuration.snapshotWidth = NSNumber(value: Double(Self.size.width))
        return try? await webView.takeSnapshot(configuration: configuration)
    }

    private func finishLoading() {
        loaded?.resume()
        loaded = nil
        opening = nil
    }

    private func finished(_ navigation: WKNavigation?) {
        if navigation === opening { finishLoading() }
    }

    /// The picture is of the artifact, not of a site its page goes to. Nobody taps here, so nothing opens outside.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        ArtifactNavigation.decide(action.request.url, tapped: false, mainFrame: action.targetFrame?.isMainFrame, home: home) == .stay
            ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished(navigation) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finished(navigation) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finished(navigation)
    }
}

/// An artifact's small picture in the list. Asked for only once its card has been in sight for a moment, so
/// scrolling past doesn't fetch or draw anything.
struct ArtifactThumbnail: View {
    let card: ArtifactCard
    let gateway: GatewayClient
    let profileId: String
    /// A picture that didn't come is asked for again when this turns true.
    let connected: Bool
    @State private var excerpt: String?
    @State private var excerptOf: Int?

    private var drawn: Bool { ["html", "svg", "mermaid", "react"].contains(card.kind) }

    var body: some View {
        if drawn {
            ArtifactPreviewImage(card: card, connected: connected) {
                guard await Self.settled() else { return nil }
                return await ArtifactPreviews.shared.image(for: card, gateway: gateway, profileId: profileId)
            }
        } else {
            ZStack {
                if let excerpt, !excerpt.isEmpty {
                    ArtifactExcerpt(card: card, excerpt: excerpt).transition(.opacity)
                } else {
                    Rectangle().fill(LK.Surface.inset)
                    Image(systemName: ArtifactRendering.symbol(card.kind)).font(.title).foregroundStyle(.tertiary)
                }
            }
            .dynamicTypeSize(.large)
            .task(id: "\(card.artifact_id)-\(card.version)-\(connected)") {
                guard excerptOf != card.version, await Self.settled() else { return }
                let got = await ArtifactPreviews.shared.excerpt(for: card, gateway: gateway, profileId: profileId)
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.2)) { excerpt = got }
                excerptOf = got == nil ? nil : card.version
            }
        }
    }

    private static func settled() async -> Bool {
        (try? await Task.sleep(nanoseconds: 250_000_000)) != nil
    }
}

/// The drawn preview, loaded when the card appears.
struct ArtifactPreviewImage: View {
    let card: ArtifactCard
    /// A picture that didn't come is asked for again when this turns true.
    var connected = true
    let load: () async -> UIImage?
    @State private var image: UIImage?
    @State private var imageOf: Int?
    @State private var tried = false

    var body: some View {
        // The picture fills the area from the top and is trimmed to it (never under the title).
        Color(uiColor: .secondarySystemBackground)
            .overlay(alignment: .top) {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .transition(.opacity)
                } else if !tried {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Image(systemName: ArtifactRendering.symbol(card.kind)).font(.title).foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .clipped()
        .task(id: "\(card.artifact_id)-\(card.version)-\(connected)") {
            guard imageOf != card.version else { return }
            let got = await load()
            guard !Task.isCancelled else { return }  // scrolled away: it asks again when it's back
            withAnimation(.easeOut(duration: 0.2)) { image = got }
            imageOf = got == nil ? nil : card.version
            tried = true
        }
    }
}
#endif

/// The first lines of code, a document, a diagram or text, coloured like the viewer.
struct ArtifactExcerpt: View {
    let card: ArtifactCard
    let excerpt: String

    private var language: String? {
        switch card.kind {
        case "code": return card.language
        case "markdown": return "markdown"
        default: return "text"
        }
    }

    var body: some View {
        Text(Self.coloured(excerpt, language: language))
            .font(.system(size: 10.5, design: .monospaced))
            .lineLimit(8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(10)
            .background(LK.Surface.inset)
            .clipped()
    }

    static func coloured(_ text: String, language: String?) -> AttributedString {
        var out = AttributedString()
        for segment in CodeHighlighter.segments(text, language: language) {
            var piece = AttributedString(segment.text)
            switch segment.kind {
            case .keyword, .tag: piece.foregroundColor = KanbanBoard.plum
            case .string: piece.foregroundColor = KanbanBoard.sand
            case .number: piece.foregroundColor = KanbanBoard.ocean
            case .comment, .meta: piece.foregroundColor = .secondary
            case .type, .function, .key: piece.foregroundColor = LK.Palette.accent
            case .added: piece.foregroundColor = .green
            case .removed: piece.foregroundColor = .red
            case .variable, .attribute, .hunk: piece.foregroundColor = .orange
            case .plain: piece.foregroundColor = .primary
            }
            out += piece
        }
        return out
    }
}
