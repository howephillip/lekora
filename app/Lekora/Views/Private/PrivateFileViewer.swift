import SwiftUI
import PDFKit
import WebKit
import Network

// A private file, shown from memory. The ordinary file viewer keeps copies on the phone, so it is never used here
// and nothing is written anywhere. What the ordinary one draws itself is drawn here too (3D models, code, text,
// tables, documents, drawings, web pages), from the bytes; of what it leaves to the iPhone's preview only photos and
// PDFs can be. No page has a network of any kind, and nothing is shared.

struct PrivateFileViewer: View {
    @ObservedObject var client: PrivateClient
    let file: PrivateFile

    @Environment(\.dismiss) private var dismiss
    @State private var shown: PrivateShown?
    @State private var failure: String?
    /// A page's own text instead of the page.
    @State private var source = false
    /// The same choices as for artifacts.
    @AppStorage("artifactWrapLines") private var wrapLines = false
    @AppStorage("artifactCodeSize") private var codeSize = 13

    /// A model turns and a page scrolls under the finger: only Done closes those.
    private var keepsDrags: Bool {
        switch shown {
        case .model?, .page?: true
        default: false
        }
    }

    /// What it is, in the ordinary viewer's words.
    private var words: String {
        if file.isChatCopy { return "Copy of a chat" }
        let named = FileKind.of(name: file.name, mime: file.mime)
        // Its name didn't say it: its content did.
        if case .page(let kind, let language, _)? = shown, named.unsure || named.opening == .iPhone {
            return ArtifactRendering.kindName(kind, language: language)
        }
        return named.words
    }

    private var options: FilePage.Options {
        guard case .page(let kind, _, _)? = shown else { return FilePage.Options() }
        // A diagram is always its own text here.
        return FilePage.options(kind: kind == "mermaid" ? "code" : kind, source: source)
    }

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(LK.Canvas.page.ignoresSafeArea())
                .navigationTitle(file.name)
                #if os(iOS)
                .navigationSubtitle(words)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                    if options != FilePage.Options() {
                        ToolbarItem(placement: .navigation) { menu }
                    }
                }
        }
        .task { await load() }
        .interactiveDismissDisabled(keepsDrags)
    }

    /// The ordinary viewer's "…", without anything that leaves.
    private var menu: some View {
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

    @ViewBuilder
    private var content: some View {
        if let shown {
            switch shown {
            case .empty:
                LKEmpty("Nothing in It", "This file is empty.", symbol: "doc")
            case .chatCopy(let text):
                reading(text)
            case .photo(let image):
                image.resizable().scaledToFit().padding(LK.Spacing.md)
                    .accessibilityLabel(file.name)
            case .pdf(let document):
                PrivatePDF(document: document)
            case .model(let model, let data):
                ModelViewer(file: model, memory: data)
            case .page(let kind, let language, let data):
                PrivatePageView(data: data, kind: kind, language: language, source: source)
                    .id(source)
            case .cannot(let why):
                LKEmpty("Can’t Show This Yet", why, symbol: LKFileText.symbol(name: file.name, mime: file.mime))
            }
        } else if let failure {
            LKEmpty.failed("Couldn’t Open It", failure) { Task { await load() } }
        } else {
            LKLoading("Opening…")
        }
    }

    private func reading(_ text: String) -> some View {
        let paragraphs = text.components(separatedBy: "\n\n")
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: LK.Spacing.md) {
                ForEach(paragraphs.indices, id: \.self) { index in
                    Text(paragraphs[index])
                        .font(LK.Typography.body)
                        .textSelection(.disabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(LK.Spacing.lg)
        }
    }

    private func load() async {
        failure = nil
        // Nothing can show it, whatever is in it: it isn't even fetched.
        if let why = PrivateShown.never(file) {
            shown = .cannot(why)
            return
        }
        do {
            let data = try await client.data(for: file)
            shown = PrivateShown.of(file, data: data)
        } catch {
            guard !Task.isCancelled else { return }
            failure = PrivateWords.reason(error)
        }
    }
}

/// What a private file is shown as: the ordinary viewer's choice (`FileKind`), made from the bytes in memory.
enum PrivateShown {
    case empty
    case chatCopy(String)
    case photo(Image)
    case pdf(PDFDocument)
    /// The 3D viewer, under the name the model reader goes by.
    case model(FileToView, Data)
    /// Laid out in the sealed web view; "html" is a page that runs there.
    case page(kind: String, language: String?, data: Data)
    /// Why not, in plain words.
    case cannot(String)

    static let unknownKind = "Lekora can’t show this kind of file yet."
    static let needsACopy = "Private can’t show this kind of file yet: it would have to keep a copy on this iPhone."
    static let damaged = "Lekora couldn’t read this file. It may be damaged."

    /// Why it can't be shown, when its name alone says so (STEP and other CAD files, archives…).
    static func never(_ file: PrivateFile) -> String? {
        guard !file.isChatCopy, !file.isImage else { return nil }
        let kind = FileKind.of(name: file.name, mime: file.mime)
        return kind.opening == FileOpening.none && !kind.unsure ? unknownKind : nil
    }

    static func of(_ file: PrivateFile, data: Data) -> PrivateShown {
        if data.isEmpty { return .empty }
        if file.isChatCopy { return String(data: data, encoding: .utf8).map { PrivateShown.chatCopy($0) } ?? .cannot(damaged) }
        if file.isImage, let image = picture(data) { return .photo(image) }
        let kind = FileKind.of(name: file.name, mime: file.mime)
        let start = Data(data.prefix(262_144))
        switch kind.settled(start: start, more: data.count > start.count, previews: { true }) {
        case .model:
            let name = FileKind.fullName(file.name, mime: file.mime)
            return .model(FileToView(id: "private-\(file.file_id)", name: name, mime: file.mime, size: data.count), data)
        case .page(let page, let language):
            return .page(kind: page, language: language, data: data)
        case .iPhone:
            if kind.words == "PDF" || file.mime == "application/pdf" {
                return PDFDocument(data: data).map { PrivateShown.pdf($0) } ?? .cannot(damaged)
            }
            if LKFileText.isPhoto(name: file.name, mime: file.mime) {
                return picture(data).map { PrivateShown.photo($0) } ?? .cannot(damaged)
            }
            return .cannot(needsACopy)
        case .none:
            return .cannot(unknownKind)
        }
    }

    /// A page's HTML, laid out as the ordinary viewer lays it out. A diagram is shown as its own text: drawing it
    /// would take the internet.
    static func layOut(_ data: Data, kind: String, language: String?, source: Bool, wrap: Bool,
                       codeSize: Int) throws -> FilePage.Made {
        let source = source || kind == "mermaid"
        let text = try FileText.read(data, kind: kind)
        if kind == "html", !source { return FilePage.Made(html: text.text) }
        return FilePage.make(text, size: data.count, kind: kind, language: language, source: source, wrap: wrap,
                             codeSize: codeSize)
    }

    private static func picture(_ data: Data) -> Image? {
        #if canImport(UIKit)
        return UIImage(data: data).map { Image(uiImage: $0) }
        #else
        return NSImage(data: data).map { Image(nsImage: $0) }
        #endif
    }
}

/// A file laid out as a page, in the sealed web view.
private struct PrivatePageView: View {
    let data: Data
    let kind: String
    let language: String?
    let source: Bool

    @State private var made: FilePage.Made?
    @State private var failure: String?
    @AppStorage("artifactWrapLines") private var wrapLines = false
    @AppStorage("artifactCodeSize") private var codeSize = 13

    var body: some View {
        ZStack {  // not a Group: that would start the task again when the page is there
            if let made {
                VStack(spacing: 0) {
                    if let partly = made.partly {
                        Label(partly, systemImage: "text.page")
                            .font(LK.Typography.caption)
                            .foregroundStyle(.secondary)
                            .padding(LK.Spacing.sm)
                    }
                    PrivateWebPageView(html: made.html, kind: kind, source: source || kind == "mermaid")
                }
            } else if let failure {
                LKEmpty("Couldn’t Open It", failure, symbol: "exclamationmark.triangle", tint: LK.Palette.warning)
            } else {
                LKLoading("Opening…")
            }
        }
        .task {
            guard made == nil else { return }
            let (data, kind, language, source, wrap, codeSize) = (data, kind, language, source, wrapLines, codeSize)
            do {
                made = try await Task.detached(priority: .userInitiated) {
                    try PrivateShown.layOut(data, kind: kind, language: language, source: source, wrap: wrap,
                                            codeSize: codeSize)
                }.value
            } catch FileText.Problem.tooBig {
                failure = "This page is too big to show on an iPhone."
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

#if canImport(UIKit)
/// A PDF to read, scroll and zoom, with nothing to select, copy, drag or open: the pages take no touches.
final class PrivatePDFView: PDFView, PDFViewDelegate {
    override var document: PDFDocument? {
        didSet { seal() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        delegate = self
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        seal()
    }

    /// PDFKit puts selection and links on the pages' own view, and dragging and the edit menu on this one. The
    /// scroll view between them keeps the scrolling and the pinch.
    private func seal() {
        documentView?.isUserInteractionEnabled = false
        gestureRecognizers?.forEach { $0.isEnabled = false }
        interactions.forEach(removeInteraction)
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool { false }

    /// Should a link be reached some other way (VoiceOver, a keyboard), it asks like any other.
    func pdfViewWillClick(onLink sender: PDFView, with url: URL) {
        PrivateLinks.ask(url)
    }
}

private struct PrivatePDF: UIViewRepresentable {
    let document: PDFDocument

    func makeUIView(context: Context) -> PrivatePDFView {
        let view = PrivatePDFView(frame: .zero)
        view.autoScales = true
        view.backgroundColor = .clear
        view.document = document
        return view
    }

    func updateUIView(_ view: PrivatePDFView, context: Context) {}
}
#else
private struct PrivatePDF: NSViewRepresentable {
    let document: PDFDocument

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.document = document
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {}
}
#endif

// MARK: - A web page, sealed

/// An HTML file running with nothing to reach: every load is blocked (a rule list, the page's own policy and a
/// proxy that goes nowhere), it can't leave the page or open another, nothing can be copied out or shared, and
/// what it stores is in memory and goes with it.
@MainActor
final class PrivateWebPage: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    /// A made-up address (.invalid never resolves), so the page has storage of its own.
    static let home = URL(string: "https://page.private.lekora.invalid/")!

    let webView: WKWebView
    /// The page couldn't be sealed, so it isn't run.
    @Published private(set) var failed = false
    /// Only our own first load goes through.
    private var opening = false
    private var shown = false

    /// - Parameter asksAboutLinks: a tapped link asks before it leaves Private. Only for a document Lekora laid out
    ///   itself, where nothing but Lekora's own words can run.
    init(asksAboutLinks: Bool = false) {
        let configuration = WKWebViewConfiguration()
        let store = WKWebsiteDataStore.nonPersistent()
        // Should the rule list ever miss something, it goes to a port nothing can listen on, its name unlooked-up.
        store.proxyConfigurations = [ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: 9))]
        configuration.websiteDataStore = store
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        // Takes away what a sealed page has no use for, WebRTC among it (which no rule list sees).
        configuration.defaultWebpagePreferences.isLockdownModeEnabled = true
        #if os(iOS)
        configuration.dataDetectorTypes = []
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsAirPlayForMediaPlayback = false
        configuration.allowsPictureInPictureMediaPlayback = false
        configuration.writingToolsBehavior = .none
        #endif
        configuration.userContentController.addUserScript(
            WKUserScript(source: Self.guardScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        if asksAboutLinks { configuration.userContentController.add(PrivateLinkAsker(), name: "lekoraPrivateLink") }
        webView = PrivateSealedWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsLinkPreview = false
        #if os(iOS)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        #endif
    }

    func show(_ html: String) async {
        guard !shown else { return }
        shown = true
        do {
            let rules = try await WKContentRuleListStore.default()
                .compileContentRuleList(forIdentifier: "lekora-private-sealed", encodedContentRuleList: Self.rules)
            guard let rules else { return failed = true }
            webView.configuration.userContentController.add(rules)
        } catch {
            return failed = true
        }
        opening = true
        webView.loadHTMLString(Self.sealed(html), baseURL: Self.home)
    }

    /// Our own page functions (wrapping and text size), never a file's.
    func run(_ script: String) {
        webView.evaluateJavaScript(script, completionHandler: nil)
    }

    /// Nothing loads but what's written into the page itself.
    static let rules = """
    [{"trigger": {"url-filter": ".*"}, "action": {"type": "block"}},
     {"trigger": {"url-filter": "^data:"}, "action": {"type": "ignore-previous-rules"}},
     {"trigger": {"url-filter": "^blob:"}, "action": {"type": "ignore-previous-rules"}}]
    """

    static let policy = "default-src 'none'; script-src 'unsafe-inline' 'unsafe-eval' data: blob:; "
        + "style-src 'unsafe-inline' data:; img-src data: blob:; font-src data:; media-src data: blob:; "
        + "connect-src data: blob:; frame-src 'none'; object-src 'none'; form-action 'none'; base-uri 'none'"

    /// The page with the policy ahead of everything in it (after its doctype, which has to come first).
    static func sealed(_ html: String) -> String {
        var head = "<meta charset=\"utf-8\"><meta http-equiv=\"Content-Security-Policy\" content=\"\(policy)\">"
            + "<meta http-equiv=\"x-dns-prefetch-control\" content=\"off\">"
            + "<style>*{-webkit-touch-callout:none!important;-webkit-user-select:none!important}"
            + "input,textarea,[contenteditable]{-webkit-user-select:text!important}</style>"
        if html.range(of: "name=[\"']?viewport", options: [.regularExpression, .caseInsensitive]) == nil {
            head += "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">"
        }
        guard let doctype = html.range(of: "^\\s*<!doctype[^>]*>", options: [.regularExpression, .caseInsensitive]) else {
            return head + html
        }
        return String(html[doctype]) + head + String(html[doctype.upperBound...])
    }

    /// The ways out that aren't loads: sharing, the clipboard, choosing files, and what the keyboard learns.
    static let guardScript = """
    (function () {
      function gone(on, name) { try { Object.defineProperty(on, name, { value: undefined, configurable: false }); } catch (e) {} }
      ['RTCPeerConnection', 'webkitRTCPeerConnection', 'RTCDataChannel', 'WebSocket', 'EventSource', 'WebTransport']
        .forEach(function (n) { gone(window, n); });
      ['share', 'canShare', 'clipboard', 'sendBeacon'].forEach(function (n) { gone(Navigator.prototype, n); });
      var command = Document.prototype.execCommand;
      Document.prototype.execCommand = function (name) {
        return /^(copy|cut)$/i.test(name) ? false : command.apply(this, arguments);
      };
      ['copy', 'cut', 'dragstart'].forEach(function (type) {
        window.addEventListener(type, function (e) { e.preventDefault(); e.stopImmediatePropagation(); }, true);
      });
      window.addEventListener('click', function (e) {
        var on = e.target;
        if (on && on.tagName === 'INPUT' && on.type === 'file') e.preventDefault();
        // A link out is stopped before it starts: WebKit can reach for its address even as the move is refused.
        var link = e.composedPath().find(function (n) { return /^(a|area)$/i.test(n.tagName) && n.hasAttribute('href'); });
        if (!link || /^(#|javascript:)/i.test(String(link.getAttribute('href')).trim())) return;
        e.preventDefault();
        // Only a laid-out document has someone to tell (`asksAboutLinks`): the app then asks.
        var asks = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.lekoraPrivateLink;
        if (asks) asks.postMessage(String(link.getAttribute('href')).trim());
      }, true);
      window.addEventListener('focusin', function (e) {
        var field = e.target;
        if (!field || !field.setAttribute) return;
        ['autocorrect', 'autocomplete', 'autocapitalize'].forEach(function (n) { field.setAttribute(n, 'off'); });
        field.setAttribute('spellcheck', 'false');
      }, true);
    })();
    """

    /// Our first load, and after that only a jump within the page. A new window (no target frame) never.
    static func allows(_ url: URL?, mainFrame: Bool?, opening: Bool) -> Bool {
        guard let url, let mainFrame else { return false }
        if !mainFrame { return ["about:blank", "about:srcdoc"].contains(url.absoluteString) }
        return opening ? url == home : url.absoluteString.hasPrefix(home.absoluteString + "#")
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard !action.shouldPerformDownload,
              Self.allows(action.request.url, mainFrame: action.targetFrame?.isMainFrame, opening: opening)
        else { return .cancel }
        if action.targetFrame?.isMainFrame == true { opening = false }
        return .allow
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }

    #if os(iOS)
    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision { .deny }

    /// No menu over a picture or a link: it would save or share it.
    func webView(_ webView: WKWebView, contextMenuConfigurationFor elementInfo: WKContextMenuElementInfo) async
        -> UIContextMenuConfiguration? { nil }
    #endif
}

private final class PrivateSealedWebView: WKWebView {
    #if os(iOS)
    /// Text being typed has an edit menu: without Share, Look Up and Translate.
    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        builder.remove(menu: .share)
        builder.remove(menu: .lookup)
        builder.remove(menu: .learn)
    }
    #endif
}

/// A link tapped in a laid-out document: it asks, like a link in a private chat.
private final class PrivateLinkAsker: NSObject, WKScriptMessageHandler {
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let text = message.body as? String, let url = URL(string: text) else { return }
        PrivateLinks.ask(url)
    }
}

private struct PrivateWebPageView: View {
    let html: String
    let kind: String
    /// Its own text is shown, not the page.
    let source: Bool
    @StateObject private var page: PrivateWebPage
    @AppStorage("artifactWrapLines") private var wrapLines = false
    @AppStorage("artifactCodeSize") private var codeSize = 13

    init(html: String, kind: String, source: Bool) {
        self.html = html
        self.kind = kind
        self.source = source
        _page = StateObject(wrappedValue: PrivateWebPage(asksAboutLinks: kind == "markdown" && !source))
    }

    /// A web page or a drawing as it was made, not Lekora's own layout of a file.
    private var asMade: Bool { ["html", "svg"].contains(kind) && !source }

    var body: some View {
        if page.failed {
            LKEmpty("Couldn’t Open It Safely", "This page wasn’t run.", symbol: "lock.slash")
        } else {
            VStack(spacing: 0) {
                PrivateWebSurface(view: page.webView)
                if asMade {
                    Label("Works offline: this page can’t reach the internet.", systemImage: "lock.fill")
                        .font(LK.Typography.caption)
                        .foregroundStyle(.secondary)
                        .padding(LK.Spacing.sm)
                }
            }
            .task {
                #if os(iOS)
                // As in the ordinary viewer: a page that names no background counts on white, and drawings are made
                // for paper.
                page.webView.isOpaque = asMade
                page.webView.overrideUserInterfaceStyle = kind == "svg" && !source ? .light : .unspecified
                #endif
                await page.show(html)
            }
            .onChange(of: wrapLines) { restyle() }
            .onChange(of: codeSize) { restyle() }
        }
    }

    private func restyle() {
        guard FilePage.showsLines(kind: kind, source: source) else { return }
        page.run(FilePage.look(wrap: wrapLines || kind == "text", codeSize: codeSize))
    }
}

#if os(iOS)
private struct PrivateWebSurface: UIViewRepresentable {
    let view: WKWebView
    func makeUIView(context: Context) -> WKWebView { view }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
#else
private struct PrivateWebSurface: NSViewRepresentable {
    let view: WKWebView
    func makeNSView(context: Context) -> WKWebView { view }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
#endif
