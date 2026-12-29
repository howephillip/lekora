import SwiftUI
import PDFKit
import WebKit
import Network

// A private file, shown from memory. The ordinary file viewer keeps copies on the phone, so it is never used
// here: pictures, PDFs, text and web pages (a small app an agent made) only, and nothing is written anywhere. A
// web page runs with no network of any kind.

struct PrivateFileViewer: View {
    @ObservedObject var client: PrivateClient
    let file: PrivateFile

    @Environment(\.dismiss) private var dismiss
    @State private var data: Data?
    @State private var failure: String?

    private var isWebPage: Bool { !file.isChatCopy && PrivateWebPage.shows(name: file.name, mime: file.mime) }

    private var isText: Bool {
        file.isChatCopy || file.mime.hasPrefix("text/") || file.mime == "application/json"
            || ["txt", "md", "csv", "json", "log"].contains((file.name as NSString).pathExtension.lowercased())
    }

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(LK.Canvas.page.ignoresSafeArea())
                .navigationTitle(file.name)
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
        }
        .task { await load() }
        // A page scrolls and drags inside itself: only Done closes it.
        .interactiveDismissDisabled(isWebPage)
    }

    @ViewBuilder
    private var content: some View {
        if let data {
            if file.isImage, let image = picture(data) {
                image.resizable().scaledToFit().padding(LK.Spacing.md)
                    .accessibilityLabel(file.name)
            } else if file.mime == "application/pdf", let document = PDFDocument(data: data) {
                PrivatePDF(document: document)
            } else if isWebPage, let html = String(data: data, encoding: .utf8) {
                PrivateWebPageView(html: html)
            } else if isText, let text = String(data: data, encoding: .utf8) {
                reading(text)
            } else {
                LKEmpty("Can’t Show This Here",
                        "Private shows pictures, PDFs, text and web pages. Your agent can still be asked about it.",
                        symbol: "doc")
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

    private func picture(_ data: Data) -> Image? {
        #if canImport(UIKit)
        return UIImage(data: data).map { Image(uiImage: $0) }
        #else
        return NSImage(data: data).map { Image(nsImage: $0) }
        #endif
    }

    private func load() async {
        failure = nil
        do {
            data = try await client.data(for: file)
        } catch {
            guard !Task.isCancelled else { return }
            failure = PrivateWords.reason(error)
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

    override init() {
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

    /// What is run here: a web page, or an SVG drawing (which a picture can't be made of any other way).
    static func shows(name: String, mime: String) -> Bool {
        let mime = mime.lowercased()
        return mime.hasPrefix("text/html") || mime == "image/svg+xml"
            || ["html", "htm", "svg"].contains((name as NSString).pathExtension.lowercased())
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
        if (link && !/^(#|javascript:)/i.test(String(link.getAttribute('href')).trim())) e.preventDefault();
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

private struct PrivateWebPageView: View {
    let html: String
    @StateObject private var page = PrivateWebPage()

    var body: some View {
        if page.failed {
            LKEmpty("Couldn’t Open It Safely", "This page wasn’t run.", symbol: "lock.slash")
        } else {
            VStack(spacing: 0) {
                PrivateWebSurface(view: page.webView)
                Label("Works offline: this page can’t reach the internet.", systemImage: "lock.fill")
                    .font(LK.Typography.caption)
                    .foregroundStyle(.secondary)
                    .padding(LK.Spacing.sm)
            }
            .task { await page.show(html) }
        }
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
