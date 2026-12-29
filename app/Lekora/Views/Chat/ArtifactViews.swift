import SwiftUI
import WebKit

// Artifacts (docs/artifacts.md): the card in the chat, the full-screen viewer (versions, edit,
// ask to change, share as file or PDF) and an agent's list.

/// Where an artifact's page may go. The viewer has no address bar, so another site in the artifact's place could
/// pass for the artifact: the page itself always stays.
enum ArtifactNavigation: Equatable {
    /// Its own page (also a place on it, "#details"), and what it has embedded.
    case stay
    /// A tapped web, mail or phone link: Safari, Mail or Phone opens it.
    case openOutside
    case refuse

    /// `mainFrame`: false for something embedded, nil for a new window. `home`: the page's made-up address.
    static func decide(_ url: URL?, tapped: Bool, mainFrame: Bool?, home: String?) -> ArtifactNavigation {
        guard let url else { return .stay }  // nowhere to go
        let scheme = url.scheme?.lowercased()
        if scheme == "https", let home, url.host?.lowercased() == home.lowercased() {
            return mainFrame == nil ? .refuse : .stay  // made up: there's nothing there for a new window
        }
        if mainFrame != nil, scheme == "about" { return .stay }
        if tapped, LKLinks.opens(url) { return .openOutside }
        return mainFrame == false ? .stay : .refuse
    }
}

/// The sealed web view every artifact is shown in. Scripts run and online content loads (the
/// owner's choice); tapped links open in Safari, and nothing else takes the artifact's place. The only
/// things that come across are the page's errors and what it keeps in localStorage, which is saved on the Hermes
/// instance and put back at the next opening (owner, 2026-11-22: cards remember their changes).
@MainActor
final class ArtifactWebController: NSObject, ObservableObject, WKNavigationDelegate, WKScriptMessageHandler {
    let webView: WKWebView
    /// Until the page has drawn (the web view can take a few seconds to start): a spinner, not a blank page.
    @Published private(set) var loading = true
    /// Each finished load (lines pages: the app then shows selection and comments).
    @Published private(set) var loads = 0
    /// Lines pages only (code and text we lay out ourselves, the artifact's text escaped): a tapped
    /// line, or a tapped comment. Pages that run the artifact's own HTML never get this bridge.
    var onLine: ((Int) -> Void)?
    var onComment: ((String) -> Void)?
    /// What the page now keeps in localStorage (after it changes; pages shown with `remembering`).
    var onPageState: (([String: String]) -> Void)? { didSet { listeners += 1 } }
    private var listeners = 0
    private let reportsErrors: Bool
    /// An error the page hit (its scripts, a diagram that wouldn't draw): only text comes across,
    /// to offer "Ask the agent to fix" (docs/artifacts.md). Nothing goes back into the page.
    @Published private(set) var pageError: String?

    /// Reports the page's errors (script errors, rejected promises, console.error) to the app.
    static let errorReporter = """
    (function () {
      function send(m) { try { window.webkit.messageHandlers.lekoraErrors.postMessage(String(m).slice(0, 600)); } catch (e) {} }
      window.addEventListener('error', function (e) { send((e.message || 'Error') + (e.lineno ? ' (line ' + e.lineno + ')' : '')); });
      window.addEventListener('unhandledrejection', function (e) { send('Unhandled: ' + ((e.reason && e.reason.message) || e.reason)); });
      var original = console.error;
      console.error = function () { send(Array.prototype.join.call(arguments, ' ')); return original.apply(console, arguments); };
    })();
    """

    /// Puts back what the page kept last time, then tells the app whenever it changes (shortly after,
    /// and when the page goes away). Pages keep text keys and values in localStorage.
    static func rememberer(_ saved: [String: String]) -> String {
        let json = (try? JSONSerialization.data(withJSONObject: saved)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return """
        (function () {
          var saved = \(json);
          try { Object.keys(saved).forEach(function (k) { localStorage.setItem(k, saved[k]); }); } catch (e) {}
          var timer = null;
          function send() {
            timer = null;
            try {
              var out = {};
              for (var i = 0; i < localStorage.length; i++) { var k = localStorage.key(i); out[k] = localStorage.getItem(k); }
              window.webkit.messageHandlers.lekoraState.postMessage(out);
            } catch (e) {}
          }
          function later() { if (timer) clearTimeout(timer); timer = setTimeout(send, 300); }
          var p = Storage.prototype, set = p.setItem, remove = p.removeItem, clear = p.clear;
          p.setItem = function () { var r = set.apply(this, arguments); if (this === localStorage) later(); return r; };
          p.removeItem = function () { var r = remove.apply(this, arguments); if (this === localStorage) later(); return r; };
          p.clear = function () { var r = clear.apply(this, arguments); if (this === localStorage) later(); return r; };
          window.__lekoraSaveNow = function () { if (timer) { clearTimeout(timer); } send(); };
          window.addEventListener('pagehide', function () { if (timer) window.__lekoraSaveNow(); });
          document.addEventListener('visibilitychange', function () { if (document.hidden && timer) window.__lekoraSaveNow(); });
        })();
        """
    }

    init(lines: Bool = false, reportsErrors: Bool = false) {
        self.reportsErrors = reportsErrors
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let relay = WeakMessageRelay()
        if lines { configuration.userContentController.add(relay, name: "lekoraLines") }
        if reportsErrors {
            configuration.userContentController.add(relay, name: "lekoraErrors")
            configuration.userContentController.add(relay, name: "lekoraState")
            configuration.userContentController.addUserScript(
                WKUserScript(source: Self.errorReporter, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        relay.target = self
        webView.navigationDelegate = self
        #if os(iOS)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        #endif
    }

    /// Each artifact gets its own made-up origin, so it can't read another one's storage.
    private var lastHTML = ""
    private var home: String?

    /// `remembering`: what the page kept last time (an artifact's own page). nil: nothing is kept
    /// (comparisons, lines pages).
    func show(_ html: String, artifactId: String, remembering: [String: String]? = nil) {
        loading = true
        pageError = nil
        lastHTML = html
        let scripts = webView.configuration.userContentController
        scripts.removeAllUserScripts()
        if reportsErrors {
            scripts.addUserScript(WKUserScript(source: Self.errorReporter, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        if let remembering {
            scripts.addUserScript(WKUserScript(source: Self.rememberer(remembering), injectionTime: .atDocumentStart,
                                               forMainFrameOnly: true))
        }
        let base = URL(string: "https://\(artifactId).artifact.lekora.invalid/")
        home = base?.host
        webView.loadHTMLString(html, baseURL: base)
    }

    /// Asks the page to report what it keeps now, if a change is still waiting (before closing).
    func saveNow() async {
        _ = try? await webView.evaluateJavaScript("window.__lekoraSaveNow && window.__lekoraSaveNow(); true")
    }

    /// The viewer closed: once the page's last change is saved, nobody listens any more. What listened holds the
    /// viewer, which holds this: its web views stayed in memory, the page still running. (Not when the viewer
    /// came back while that was being saved: it listens again.)
    func close() async {
        let mine = listeners
        await saveNow()
        if listeners == mine { onPageState = nil }
    }

    func pdf() async throws -> Data {
        try await webView.pdf()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loading = false
        loads += 1
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "lekoraState" {
            guard let body = message.body as? [String: Any] else { return }
            onPageState?(body.compactMapValues { $0 as? String })
            return
        }
        if message.name == "lekoraErrors" {
            // WebKit can report a page's error twice: once hidden ("Script error.") and once with its
            // real text. The real one wins.
            if let text = message.body as? String, !text.isEmpty,
               pageError == nil || (pageError == "Script error." && text != "Script error.") {
                pageError = text
                if text == "Script error." { Task { await findHiddenError() } }
            }
            return
        }
        guard let body = message.body as? [String: Any] else { return }
        if let line = body["line"] as? Int { onLine?(line) }
        if let id = body["edit"] as? String { onComment?(id) }
    }

    /// WebKit hides a page's error text from the page ("Script error."). Only code that catches an
    /// error sees it, so a hidden copy of the page is run with each script wrapped to catch, and the
    /// first real message replaces the hidden one. (A syntax error is found without running anything.)
    static let errorFinder = """
    const parsed = new DOMParser().parseFromString(source, "text/html");
    const scripts = [...parsed.querySelectorAll("script:not([src])")].filter(s => !s.type || /javascript|ecmascript/i.test(s.type));
    for (const s of scripts) { try { new Function(s.textContent); } catch (e) { return "Syntax error: " + e.message; } }
    for (const s of scripts) {
      s.textContent = "try {\\n" + s.textContent + "\\n} catch (e) { parent.postMessage({ lekoraError: (e && e.message) || String(e) }, '*'); }";
    }
    return await new Promise(done => {
      const frame = document.createElement("iframe");
      frame.setAttribute("sandbox", "allow-scripts");
      frame.style.cssText = "position:absolute;width:1px;height:1px;left:-9999px;visibility:hidden";
      const finish = (m) => { window.removeEventListener("message", listen); frame.remove(); done(m); };
      const listen = (e) => { if (e.source === frame.contentWindow && e.data && e.data.lekoraError) finish(e.data.lekoraError); };
      window.addEventListener("message", listen);
      setTimeout(() => finish(null), 4000);
      frame.srcdoc = "<!doctype html>" + parsed.documentElement.outerHTML;
      document.body.appendChild(frame);
    });
    """

    private func findHiddenError() async {
        let source = lastHTML
        guard let found = try? await webView.callAsyncJavaScript(Self.errorFinder, arguments: ["source": source],
                                                                in: nil, contentWorld: .defaultClient) as? String,
              !found.isEmpty, lastHTML == source, pageError == "Script error." else { return }
        pageError = found
    }

    /// Our own page functions (lines pages), never the artifact's.
    func run(_ script: String) {
        webView.evaluateJavaScript(script, completionHandler: nil)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loading = false
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        switch ArtifactNavigation.decide(action.request.url, tapped: action.navigationType == .linkActivated,
                                         mainFrame: action.targetFrame?.isMainFrame, home: home) {
        case .stay:
            return .allow
        case .refuse:
            return .cancel
        case .openOutside:
            #if os(iOS)
            if let url = action.request.url { await UIApplication.shared.open(url) }
            #endif
            return .cancel
        }
    }
}

/// Holds the page's messages without keeping the controller alive (WebKit retains handlers).
private final class WeakMessageRelay: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

#if os(iOS)
struct ArtifactWebView: UIViewRepresentable {
    let controller: ArtifactWebController
    func makeUIView(context: Context) -> WKWebView { controller.webView }
    func updateUIView(_ view: WKWebView, context: Context) {}
}

/// The system share sheet for a file made on the spot (the artifact as a file, or its PDF).
struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#else
struct ArtifactWebView: NSViewRepresentable {
    let controller: ArtifactWebController
    func makeNSView(context: Context) -> WKWebView { controller.webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
#endif

// MARK: - The card in the chat

struct LKArtifactCard: View {
    let artifact: ArtifactCard
    let fromUser: Bool
    /// An older card of an artifact that has a newer one below: one quiet line (it lives at the newest).
    var compact = false
    #if canImport(UIKit)
    /// Draws a page, image, diagram or component for the card's preview (nil: no picture).
    var preview: (() async -> UIImage?)?
    /// A picture that didn't come is asked for again when this turns true.
    var connected = true
    #endif
    let open: () -> Void

    init(artifact: ArtifactCard, fromUser: Bool, compact: Bool = false, open: @escaping () -> Void) {
        self.artifact = artifact
        self.fromUser = fromUser
        self.compact = compact
        self.open = open
    }

    #if canImport(UIKit)
    init(artifact: ArtifactCard, fromUser: Bool, compact: Bool = false, connected: Bool = true,
         preview: (() async -> UIImage?)?, open: @escaping () -> Void) {
        self.init(artifact: artifact, fromUser: fromUser, compact: compact, open: open)
        self.preview = preview
        self.connected = connected
    }
    #endif

    /// The preview at the top of the card (as Claude's artifacts show one).
    @ViewBuilder
    private var previewArea: some View {
        if let excerpt = artifact.excerpt, !excerpt.isEmpty {
            ArtifactExcerpt(card: artifact, excerpt: excerpt)
        } else {
            #if canImport(UIKit)
            if let preview, ["html", "svg", "mermaid", "react"].contains(artifact.kind) {
                ArtifactPreviewImage(card: artifact, connected: connected, load: preview)
            }
            #endif
        }
    }

    private var hasPreview: Bool {
        if artifact.excerpt?.isEmpty == false { return true }
        #if canImport(UIKit)
        return preview != nil && ["html", "svg", "mermaid", "react"].contains(artifact.kind)
        #else
        return false
        #endif
    }

    private var subtitle: String {
        let kind = ArtifactRendering.kindName(artifact.kind, language: artifact.language)
        switch artifact.action {
        case "updated": return "\(kind) · Updated to v\(artifact.version)"
        case "edited": return "You edited · v\(artifact.version)"
        default: return artifact.version > 1 ? "\(kind) · v\(artifact.version)" : kind
        }
    }

    var body: some View {
        if compact {
            HStack {
                if fromUser { Spacer(minLength: LK.Size.bubbleSideMargin) }
                Button(action: open) {
                    Label("\(artifact.title) · v\(artifact.version) · newer version below", systemImage: ArtifactRendering.symbol(artifact.kind))
                        .font(LK.Typography.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens the newest version")
                if !fromUser { Spacer(minLength: LK.Size.bubbleSideMargin) }
            }
        } else {
            full
        }
    }

    private var full: some View {
        HStack {
            if fromUser { Spacer(minLength: LK.Size.bubbleSideMargin) }
            Button(action: open) {
                VStack(spacing: 0) {
                if hasPreview {
                    previewArea
                        .frame(height: 140)
                        .frame(maxWidth: .infinity)
                        .clipped()
                        .allowsHitTesting(false)
                    Divider()
                }
                HStack(spacing: LK.Spacing.sm) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(fromUser ? Color.white.opacity(0.2) : LK.Palette.accent.opacity(0.14))
                        Image(systemName: ArtifactRendering.symbol(artifact.kind))
                            .font(.system(size: 20, weight: .medium))
                    }
                    .frame(width: 46, height: 46)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(artifact.title)
                            .font(LK.Typography.subheadline.weight(.semibold))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Text(subtitle)
                            .font(LK.Typography.caption)
                            .opacity(0.75)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .opacity(0.5)
                }
                .foregroundStyle(fromUser ? LK.Palette.onAccent : .primary)
                .padding(LK.Spacing.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(fromUser ? LK.Surface.accent : LK.Surface.inset)  // solid: the title never sits on the picture
                }
                .frame(maxWidth: 300, alignment: .leading)
                .clipShape(RoundedRectangle(cornerRadius: LK.Radius.bubble, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: LK.Radius.bubble, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(artifact.title), \(subtitle)")
            .accessibilityHint("Opens it")
            if !fromUser { Spacer(minLength: LK.Size.bubbleSideMargin) }
        }
    }
}

/// On your own message: which artifact it's about ("ask to change").
struct LKArtifactChip: View {
    let artifact: ArtifactCard
    let open: () -> Void

    var body: some View {
        HStack {
            Spacer(minLength: LK.Size.bubbleSideMargin)
            Button(action: open) {
                Label(artifact.title, systemImage: ArtifactRendering.symbol(artifact.kind))
                    .font(LK.Typography.caption.weight(.semibold))
                    .lineLimit(1)
                    .padding(.horizontal, LK.Spacing.sm)
                    .padding(.vertical, 4)
                    .background(LK.Surface.inset, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("About \(artifact.title)")
        }
    }
}

// MARK: - The viewer

struct ArtifactViewer: View {
    @ObservedObject var gateway: GatewayClient
    let profileId: String
    let artifactId: String
    let agentName: String
    /// Shown until it has loaded (the card's title).
    var title: String = "Artifact"
    /// Something was sent to the agent (it answers in its Lekora chat), for a page that isn't that chat.
    var sent: (() -> Void)?
    /// The chat requests about it go to, asked for as one is sent (nil: `profileId`'s).
    var chatForRequests: (() async throws -> String)?

    @Environment(\.dismiss) private var dismiss
    @StateObject private var web = ArtifactWebController(reportsErrors: true)
    @State private var showChanges = false
    /// Code, text and Show Source: lines you can tap to comment on (docs/artifacts.md, "Comments").
    @StateObject private var linesPage = ArtifactWebController(lines: true)
    @State private var source = false
    @State private var selection: ClosedRange<Int>?
    @State private var anchor: Int?
    @State private var comments: [CommentDraft] = []
    /// What's typed for the whole review, and in Ask to Change: here, so closing a sheet doesn't lose it.
    @State private var reviewNote = ""
    @State private var request = ""
    @State private var commenting: CommentTarget?
    @State private var reviewing = false
    @State private var detail: ArtifactDetail?
    /// What the page remembers (kept on the Hermes instance; put back each time it's shown).
    @State private var pageState: [String: String] = [:]
    @State private var failure: String?
    @State private var toast: LKToast?
    @State private var choosingVersion = false
    /// The version Edit Myself opened on: it stays that one when a newer version loads underneath.
    @State private var editing: EditedVersion?
    @State private var asking = false
    @State private var sharing: URL?
    @State private var working = false
    /// Code and text: wrap long lines, and the text size (kept for next time).
    @AppStorage("artifactWrapLines") private var wrapLines = false
    @AppStorage("artifactCodeSize") private var codeSize = 13

    private var isLatest: Bool { detail.map { $0.shown_version == $0.version } ?? true }
    /// Show Changes is on and there's a version before this one to compare with.
    private var comparing: Bool { ArtifactChanges.comparing(showChanges, shown: detail?.shown_version) }
    private var showsLines: Bool {
        !comparing && (detail.map { ArtifactRendering.commentable(kind: $0.kind, source: source) } ?? false)
    }
    private var page: ArtifactWebController { showsLines ? linesPage : web }
    private var connected: Bool {
        if case .connected = gateway.state { return true }
        return false
    }
    /// Something else is the thing to do now (a comment to write or send): Ask to Change steps back.
    private var commentingNow: Bool { (showsLines && selection != nil) || !comments.isEmpty }

    var body: some View {
        NavigationStack {
            // The page ends where the bars begin, so its last lines are never under them.
            ZStack {
                ArtifactWebView(controller: web)
                    .opacity(detail == nil || web.loading || showsLines ? 0 : 1)
                    .animation(.easeOut(duration: 0.2), value: web.loading)
                    .allowsHitTesting(!showsLines)
                ArtifactWebView(controller: linesPage)
                    .opacity(detail == nil || linesPage.loading || !showsLines ? 0 : 1)
                    .animation(.easeOut(duration: 0.2), value: linesPage.loading)
                    .allowsHitTesting(showsLines)
                if detail == nil {
                    LKPage { waiting }
                } else if page.loading {
                    ProgressView()
                }
            }
            .lkToast($toast)
            .safeAreaInset(edge: .top, spacing: 0) { topCards }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    commentBar
                    bottomBar
                }
            }
            .ignoresSafeArea(.keyboard, edges: .bottom)  // typing in a page: the bar stays down, the page makes its own room
            .navigationTitle(detail?.title ?? title)
            .navigationSubtitle(detail.map { ArtifactRendering.kindName($0.kind, language: $0.language) } ?? "")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { toolbar }
            .sheet(isPresented: $choosingVersion) {
                if let detail {
                    ArtifactVersionsSheet(detail: detail, agentName: agentName) { version in Task { await load(version) } }
                        .presentationDetents([.medium, .large])
                }
            }
            .sheet(item: $editing) { edited in
                ArtifactEditor(detail: edited.detail, saving: saving(edited.detail)) { version in
                    Task { await load(nil) }
                    show("Saved as version \(version)")
                }
            }
            .sheet(isPresented: $asking) {
                if let detail {
                    AskToChangeSheet(title: detail.title, agentName: agentName, request: $request) { request in
                        guard let chat = await requestChat() else {
                            self.request = request  // kept, to try again
                            return
                        }
                        await gateway.sendMessage(request, about: detail.card, to: chat)
                        sent?()
                        dismiss()  // back to the chat, where the agent answers
                    }
                    .presentationDetents([.medium, .large])
                }
            }
            #if os(iOS)
            .sheet(item: Binding(get: { sharing.map(SharedFile.init) }, set: { if $0 == nil { sharing = nil } })) { file in
                ShareSheet(url: file.url).presentationDetents([.medium, .large])
            }
            #endif
            .sheet(item: $commenting) { target in
                CommentSheet(target: target, agentName: agentName, newest: detail?.version) { text in
                    comments.keep(target, text: text)
                    clearSelection()
                } delete: {
                    comments.removeAll { $0.id == target.id }
                }
                .presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $reviewing) {
                if let detail {
                    ReviewSheet(title: detail.title, agentName: agentName, newest: detail.version, comments: $comments,
                                note: $reviewNote) {
                        guard let chat = await requestChat() else { return }  // the comments are kept
                        let drafts = comments
                        await gateway.sendMessage(ArtifactWords.reviewNote(reviewNote, on: drafts), about: detail.card,
                                                  review: drafts.map(\.comment), to: chat)
                        sent?()
                        comments = []
                        reviewNote = ""
                        dismiss()  // back to the chat, where the agent answers
                    }
                }
            }
            .task {
                let drafts = loadDrafts()
                comments = drafts.drafts
                reviewNote = drafts.note ?? ""
                web.onPageState = { state in
                    guard state != pageState else { return }
                    pageState = state
                    let (gateway, id, profile) = (gateway, artifactId, profileId)
                    Task { try? await gateway.saveArtifactPageState(id, state: state, in: profile) }
                }
                linesPage.onLine = { tapLine($0) }
                linesPage.onComment = { id in
                    if let draft = comments.first(where: { $0.id == id }) { commenting = CommentTarget(draft) }
                }
                await load(nil)
            }
            .onDisappear {
                linesPage.onLine = nil
                linesPage.onComment = nil
                Task { [web] in await web.close() }
            }
            .onChange(of: linesPage.loads) { _, _ in showMarks() }
            .onChange(of: comments) { _, _ in
                saveDrafts()
                showMarks()
            }
            .onChange(of: reviewNote) { _, _ in saveDrafts() }
            .onChange(of: selection) { _, _ in showMarks() }
            .onChange(of: source) { _, _ in
                selection = nil
                if let detail { render(detail) }
            }
            .onChange(of: showChanges) { _, _ in
                selection = nil
                if let detail { render(detail) }
            }
            .onChange(of: wrapLines) { _, _ in if let detail { render(detail) } }
            .onChange(of: codeSize) { _, _ in if let detail { render(detail) } }
            .onChange(of: connected) { _, now in if now, detail == nil { Task { await load(nil) } } }
            .onChange(of: gateway.artifactVersions[artifactId]) { _, newest in
                // Changed elsewhere (the agent, another phone): show the newest, if that's what's open.
                if let newest, let detail, isLatest, newest > detail.version { Task { await load(nil) } }
            }
        }
    }

    /// Nothing to show yet: on its way, not connected, or it didn't load.
    @ViewBuilder
    private var waiting: some View {
        if let failure {
            if connected {
                LKEmpty.failed("Couldn't Open It", failure) {
                    self.failure = nil
                    Task { await load(nil) }
                }
            } else {
                LKEmpty.notConnected("This artifact is", gateway.savedHost?.instanceName)
            }
        } else {
            LKLoading("Opening…")
        }
    }

    // MARK: - Over the page: an older version, or an error it hit

    @ViewBuilder
    private var topCards: some View {
        VStack(spacing: LK.Spacing.sm) {
            if let detail, !isLatest {
                LKHeadRow {
                    Text("Version \(detail.shown_version) of \(detail.version)").font(LK.Typography.subheadline.weight(.semibold))
                } button: {
                    HStack(spacing: LK.Spacing.sm) {
                        LKPillButton("Newest") { Task { await load(nil) } }
                            .accessibilityHint("Goes back to the newest version")
                        LKPillButton(working ? "Restoring…" : "Restore", filled: true) { restore() }
                            .disabled(working)
                            .accessibilityLabel("Restore This Version")
                            .accessibilityHint("Saves it as the newest version")
                    }
                    .fixedSize()
                }
                .floatingCard()
            }
            if let detail, let error = web.pageError, !showsLines, !comparing {
                // The page hit an error: say so, and offer the agent a fix (as Claude does).
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: LK.Spacing.sm) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(LK.Palette.warning).accessibilityHidden(true)
                        Text("This \(ArtifactRendering.kindName(detail.kind).lowercased()) hit an error")
                    }
                    .font(LK.Typography.subheadline.weight(.semibold))
                    Text(error).font(.system(.caption, design: .monospaced)).lineLimit(3).foregroundStyle(.secondary)
                    LKPillButton("Ask \(agentName) to Fix", filled: true) {
                        Task {
                            guard let chat = await requestChat() else { return }
                            await gateway.sendMessage("The artifact shows this error:\n\(error)\nPlease fix it.", about: detail.card, to: chat)
                            sent?()
                            dismiss()
                        }
                    }
                }
                .floatingCard(tint: LK.Palette.warning)
            }
        }
    }

    // MARK: - The bars

    /// Calm on purpose: one "…" menu and Done at the top, so the title keeps its place; at the bottom what's used
    /// most: Share, the versions, and Ask to Change.
    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) {
            Button("Done") { dismiss() }
        }
        ToolbarItem(placement: .navigation) {
            if let detail {
                Menu { more(detail) } label: { Label("More", systemImage: "ellipsis") }
            }
        }
    }

    /// Its own bar rather than the system's, which hid Ask to Change behind a second "…" when there were versions.
    @ViewBuilder
    private var bottomBar: some View {
        if let detail {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    shareMenu(detail)
                    Spacer(minLength: 6)
                    if detail.version > 1 {
                        stepper(detail)
                        Spacer(minLength: 6)
                    }
                    askButton
                }
                VStack(spacing: LK.Spacing.sm) {
                    HStack(spacing: LK.Spacing.sm) {
                        shareMenu(detail)
                        Spacer(minLength: 0)
                        stepper(detail)
                    }
                    askButton.frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .buttonStyle(.plain)
            .dynamicTypeSize(...DynamicTypeSize.xLarge)  // like the system's bars
            .padding(.horizontal, LK.Spacing.md)
            .padding(.top, 6)
            .padding(.bottom, LK.Spacing.xs)
        }
    }

    private func shareMenu(_ detail: ArtifactDetail) -> some View {
        Menu {
            Button("Share File", systemImage: "doc") { shareFile(detail) }
            Button("Share as PDF", systemImage: "doc.richtext") { sharePDF(detail) }
            Button("Copy", systemImage: "doc.on.doc") { copy(detail) }
        } label: {
            Image(systemName: "square.and.arrow.up").font(.body.weight(.medium))
                .foregroundStyle(LK.Palette.accent)
                .frame(width: 46, height: 46)
                .contentShape(Circle())
        }
        .glassEffect(LK.Glass.control, in: Circle())
        .disabled(working)
        .accessibilityLabel("Share")
    }

    /// Step through versions (as Claude's artifacts do); the number opens them all.
    private func stepper(_ detail: ArtifactDetail) -> some View {
        HStack(spacing: 0) {
            step("Previous Version", "chevron.left", to: detail.shown_version - 1, off: detail.shown_version <= 1)
            Button { choosingVersion = true } label: {
                Text("\(detail.shown_version) of \(detail.version)")
                    .font(LK.Typography.subheadline.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                    .frame(minWidth: 46, minHeight: 46)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Version \(detail.shown_version) of \(detail.version)")
            .accessibilityHint("Shows every version")
            step("Next Version", "chevron.right", to: detail.shown_version + 1, off: detail.shown_version >= detail.version)
        }
        .fixedSize()
        .glassEffect(LK.Glass.control, in: Capsule())
    }

    private func step(_ title: String, _ symbol: String, to version: Int, off: Bool) -> some View {
        Button { Task { await load(version) } } label: {
            Image(systemName: symbol).font(.body.weight(.semibold))
                .foregroundStyle(off ? AnyShapeStyle(.tertiary) : AnyShapeStyle(LK.Palette.accent))
                .frame(width: 44, height: 46)
                .contentShape(Rectangle())
        }
        .disabled(off)
        .accessibilityLabel(title)
    }

    /// The main button, unless there's a comment to write or send.
    private var askButton: some View {
        Button { asking = true } label: {
            Text("Ask to Change").font(LK.Typography.subheadline.weight(.semibold))
                .foregroundStyle(commentingNow ? LK.Palette.accent : LK.Palette.onAccent)
                .fixedSize()
                .padding(.horizontal, 14)
                .frame(minHeight: 46)
                .contentShape(Capsule())
        }
        .glassEffect(commentingNow ? LK.Glass.control : LK.Glass.control.tint(LK.Palette.accent), in: Capsule())
    }

    /// Everything else, in one flat menu.
    @ViewBuilder
    private func more(_ detail: ArtifactDetail) -> some View {
        Section {
            Button("Edit Myself…", systemImage: "pencil") { editing = EditedVersion(detail: detail) }
                .disabled(!isLatest)
            Button("All Versions…", systemImage: "clock.arrow.circlepath") { choosingVersion = true }
        }
        Section {
            if detail.shown_version > 1 {
                // What changed since the version before (added green, removed red).
                Toggle("Show Changes", systemImage: "plusminus", isOn: $showChanges)
            }
            if ["html", "svg", "markdown", "mermaid", "react"].contains(detail.kind) {
                // The source, as lines you can comment on.
                Toggle("Show Source", systemImage: "chevron.left.forwardslash.chevron.right", isOn: $source)
            }
        }
        if showsLines {
            Section {
                if detail.kind != "text" {
                    Toggle("Wrap Long Lines", systemImage: "text.word.spacing", isOn: $wrapLines)
                }
                Button("Larger Text", systemImage: "textformat.size.larger") { codeSize = min(codeSize + 1, 24) }
                Button("Smaller Text", systemImage: "textformat.size.smaller") { codeSize = max(codeSize - 1, 9) }
            }
        }
    }

    private func load(_ version: Int?) async {
        do {
            open(try await gateway.artifact(artifactId, version: version, in: profileId))
        } catch {
            guard !Task.isCancelled else { return }
            if detail == nil {
                failure = error.localizedDescription
            } else {
                show("Couldn't open that version: \(error.localizedDescription)")
            }
        }
    }

    private func open(_ got: ArtifactDetail) {
        detail = got
        pageState = got.page_state ?? [:]
        failure = nil
        render(got)
    }

    private func render(_ detail: ArtifactDetail) {
        if comparing {
            Task {
                // Compared with the version before the one shown.
                let before = try? await gateway.artifact(artifactId, version: detail.shown_version - 1, in: profileId).content
                // Another version was opened, or the switch turned off, while it loaded.
                guard comparing, self.detail?.shown_version == detail.shown_version else { return }
                guard let before else {
                    showChanges = false  // back to the version itself; never compared with nothing
                    return show("Couldn't load the version before")
                }
                web.show(ArtifactRendering.changesPage(from: before, to: detail.content, codeSize: codeSize),
                         artifactId: detail.artifact_id)
            }
            return
        }
        let html = ArtifactRendering.html(kind: detail.kind, content: detail.content, language: detail.language,
                                          wrap: wrapLines, codeSize: codeSize, source: source)
        page.show(html, artifactId: detail.artifact_id, remembering: showsLines ? nil : pageState)
    }

    private func copy(_ detail: ArtifactDetail) {
        #if os(iOS)
        UIPasteboard.general.string = detail.content
        #endif
        show("Copied")
    }

    // MARK: - Comments on lines (docs/artifacts.md, "Comments")

    @ViewBuilder
    private var commentBar: some View {
        if showsLines, let selection {
            LKHeadRow {
                VStack(alignment: .leading, spacing: 0) {
                    Text(ArtifactWords.lines(selection.lowerBound, selection.upperBound))
                        .font(LK.Typography.subheadline.weight(.semibold))
                    if selection.count == 1 {
                        Text("Tap another for a range").font(LK.Typography.caption).foregroundStyle(.secondary)
                    }
                }
            } button: {
                HStack(spacing: LK.Spacing.sm) {
                    LKPillButton("Clear") { clearSelection() }
                    LKPillButton("Comment", filled: true) { commentOnSelection() }
                }
                .fixedSize()
            }
            .floatingCard()
        } else if !comments.isEmpty {
            LKHeadRow {
                Label(ArtifactWords.comments(comments.count), systemImage: "text.bubble")
                    .font(LK.Typography.subheadline.weight(.semibold))
            } button: {
                LKPillButton("Review & Send", filled: true) { reviewing = true }.fixedSize()
            }
            .floatingCard()
        } else if showsLines, linesPage.loading == false, detail != nil {
            Text("Tap a line to comment on it")
                .font(LK.Typography.footnote)
                .foregroundStyle(.secondary)
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(LK.Canvas.card, in: Capsule())
                .padding(.vertical, 6)
        }
    }

    /// First tap selects a line; another extends it to a range; the same line again clears it.
    private func tapLine(_ line: Int) {
        if let anchor, let selection {
            if selection.count == 1, line == anchor {
                clearSelection()
            } else {
                self.selection = min(anchor, line)...max(anchor, line)
            }
        } else {
            anchor = line
            selection = line...line
        }
    }

    private func clearSelection() {
        selection = nil
        anchor = nil
    }

    private func commentOnSelection() {
        guard let selection, let detail else { return }
        commenting = CommentTarget(id: UUID().uuidString, start: selection.lowerBound, end: selection.upperBound,
                                   quote: ArtifactRendering.lines(detail.content, from: selection.lowerBound, to: selection.upperBound),
                                   version: detail.shown_version, text: "", isNew: true)
    }

    /// The selection and comments, drawn on our own lines page.
    private func showMarks() {
        guard showsLines, !linesPage.loading else { return }
        let shown = detail?.shown_version
        let list = comments.map { draft in
            ["id": draft.id, "start": draft.comment.line_start, "end": draft.comment.line_end, "text": draft.comment.comment,
             // On another version the same lines may read differently.
             "label": draft.comment.lines + (draft.madeOn(otherThan: shown).map { " · on version \($0)" } ?? "")] as [String: Any]
        }
        if let data = try? JSONSerialization.data(withJSONObject: list), let json = String(data: data, encoding: .utf8) {
            linesPage.run("window.lkComments && lkComments(\(json))")
        }
        if let selection {
            linesPage.run("window.lkSelect && lkSelect(\(selection.lowerBound), \(selection.upperBound))")
        } else {
            linesPage.run("window.lkSelect && lkSelect(null)")
        }
    }

    /// Drafts stay on this phone until they're sent (per Hermes instance and artifact).
    private var draftsKey: String { "artifactReview.\(gateway.savedHost?.instanceId ?? "").\(artifactId)" }

    private func loadDrafts() -> CommentDrafts {
        guard let data = UserDefaults.standard.data(forKey: draftsKey),
              let drafts = try? JSONDecoder().decode(CommentDrafts.self, from: data) else { return CommentDrafts([]) }
        return drafts
    }

    private func saveDrafts() {
        if comments.isEmpty && reviewNote.isEmpty {
            UserDefaults.standard.removeObject(forKey: draftsKey)
        } else if let data = try? JSONEncoder().encode(CommentDrafts(comments, note: reviewNote)) {
            UserDefaults.standard.set(data, forKey: draftsKey)
        }
    }

    /// Saves over the version the editor opened on, whatever has loaded here since.
    private func saving(_ edited: ArtifactDetail) -> ArtifactSaving {
        ArtifactSaving(base: edited.version) { content, base in
            try await gateway.saveArtifact(artifactId, content: content, baseVersion: base, in: profileId).version
        } newest: {
            let got = try await gateway.artifact(artifactId, in: profileId)
            if isLatest { open(got) }
            return got.version
        }
    }

    private func restore() {
        guard let detail else { return }
        working = true
        Task {
            defer { working = false }
            do {
                let latest = try await gateway.artifact(artifactId, in: profileId)
                _ = try await gateway.saveArtifact(artifactId, content: detail.content, baseVersion: latest.version,
                                                   note: "Restored version \(detail.shown_version)", in: profileId)
                await load(nil)
                show("Restored as version \(self.detail?.version ?? 0)")
            } catch {
                show("Couldn't restore it: \(error.localizedDescription)")
            }
        }
    }

    private func shareFile(_ detail: ArtifactDetail) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            ArtifactRendering.fileName(title: detail.title, kind: detail.kind, language: detail.language))
        do {
            try detail.content.write(to: url, atomically: true, encoding: .utf8)
            sharing = url
        } catch {
            show("Couldn't make the file: \(error.localizedDescription)")
        }
    }

    private func sharePDF(_ detail: ArtifactDetail) {
        working = true
        Task {
            defer { working = false }
            do {
                let data = try await page.pdf()
                let name = ArtifactRendering.fileName(title: detail.title, kind: "text", language: nil)
                    .replacingOccurrences(of: ".txt", with: ".pdf")
                let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
                try data.write(to: url)
                sharing = url
            } catch {
                show("Couldn't make a PDF: \(error.localizedDescription)")
            }
        }
    }

    private func show(_ text: String) { toast = LKToast(text: text) }

    /// Nil: there's no chat to send it to just now, and it's been said.
    private func requestChat() async -> String? {
        guard let chatForRequests else { return profileId }
        do { return try await chatForRequests() }
        catch {
            show((error as? HostError)?.reason ?? "Couldn't open a chat for it: \(error.localizedDescription)")
            return nil
        }
    }
}

private extension View {
    /// A soft card that floats over the page (an artifact), leaving it room at large text sizes.
    func floatingCard(tint: Color? = nil) -> some View {
        dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .lkSoftCard(padding: 12, tint: tint)
            .overlay {  // set apart from whatever the page's colour is
                RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous).strokeBorder(.quaternary, lineWidth: 0.5)
            }
            .padding(.horizontal, LK.Spacing.md)
            .padding(.vertical, 6)
    }
}

/// Every version, newest first: who made it, its note and when. Tap one to open it.
struct ArtifactVersionsSheet: View {
    let detail: ArtifactDetail
    let agentName: String
    let open: (Int) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            LKPage {
                LKRowsCard {
                    ForEach(detail.versions.sorted { $0.version > $1.version }) { version in
                        Button {
                            open(version.version)
                            dismiss()
                        } label: { row(version) }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(version.version == detail.shown_version ? .isSelected : [])
                    }
                }
                LKSectionNote("Open an older one to look at it or restore it. Nothing is ever lost.")
            }
            .navigationTitle("Versions")
            .navigationSubtitle(detail.title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .tint(LK.Palette.accent)
    }

    private func row(_ version: ArtifactVersionInfo) -> some View {
        HStack(spacing: LK.Spacing.md) {
            VStack(alignment: .leading, spacing: 3) {
                LKFlow(spacing: 8, lineSpacing: 4) {
                    Text("Version \(version.version)").font(LK.Typography.body.weight(.semibold))
                    if version.version == detail.version { LKTag("Newest", tint: LK.Palette.accent) }
                }
                if let note = version.note, !note.isEmpty {
                    Text(note).font(LK.Typography.subheadline).foregroundStyle(.primary).lineLimit(6)
                }
                Text(ArtifactWords.madeBy(version, agentName: agentName)).font(LK.Typography.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if version.version == detail.shown_version {
                Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(LK.Palette.accent)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 8)
        .frame(minHeight: 52)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// The version Edit Myself opened on.
private struct EditedVersion: Identifiable {
    let detail: ArtifactDetail
    var id: Int { detail.version }
}

/// Saving what was typed in the editor. The version it was started from stays the base, so a version saved
/// meanwhile (by the agent, or on another phone) is never overwritten unnoticed: the text is kept, and saving it
/// as the newest is a choice of its own. The other version stays under Versions either way.
@MainActor
final class ArtifactSaving: ObservableObject {
    let base: Int
    /// A newer version was saved meanwhile (`newer`: which, once known). Only `saveAsNewest` saves from here.
    @Published private(set) var conflict = false
    @Published private(set) var newer: Int?
    private let send: (String, Int) async throws -> Int
    private let newest: () async throws -> Int

    init(base: Int, send: @escaping (String, Int) async throws -> Int, newest: @escaping () async throws -> Int) {
        self.base = base
        self.send = send
        self.newest = newest
    }

    /// The version it became; nil when there's a newer one than the editor started from.
    func save(_ text: String) async throws -> Int? { try await save(text, over: base) }

    /// "Save Mine as Newest": over the newer version the user was told about. nil when yet another one came.
    func saveAsNewest(_ text: String) async throws -> Int? {
        let known: Int
        if let newer { known = newer } else { known = try await newest() }
        return try await save(text, over: known)
    }

    private func save(_ text: String, over version: Int) async throws -> Int? {
        do {
            return try await send(text, version)
        } catch let error as HostError where error.code == "ARTIFACT_CHANGED" {
            conflict = true
            newer = try? await newest()
            return nil
        }
    }
}

enum ArtifactChanges {
    /// Version 1 has nothing before it, so it shows as itself (with its line tools) even while the switch is on.
    static func comparing(_ on: Bool, shown: Int?) -> Bool { on && (shown ?? 1) > 1 }
}

/// A comment waiting to be sent, and the version it was written on (nil: kept by an older Lekora).
struct CommentDraft: Equatable, Identifiable {
    var comment: ReviewComment
    var version: Int?
    var id: String { comment.id }

    /// The version it was made on, when that isn't this one.
    func madeOn(otherThan shown: Int?) -> Int? { version == shown ? nil : version }
}

extension [CommentDraft] {
    /// A new comment goes in line order; a changed one keeps its lines and its version.
    mutating func keep(_ target: CommentTarget, text: String) {
        let draft = CommentDraft(comment: ReviewComment(lineStart: target.start, lineEnd: target.end, quote: target.quote,
                                                        comment: text, id: target.id), version: target.version)
        if let index = firstIndex(where: { $0.id == target.id }) {
            self[index] = draft
        } else {
            append(draft)
            sort { ($0.comment.line_start, $0.comment.line_end) < ($1.comment.line_start, $1.comment.line_end) }
        }
    }
}

/// What's kept on this phone until it's sent. Reads what older versions of Lekora kept (`ReviewDraft`: no versions, no note).
struct CommentDrafts: Codable {
    private var comments: [Stored]
    var note: String?
    private struct Stored: Codable {
        let id: String
        let start: Int
        let end: Int
        let quote: String
        let comment: String
        let version: Int?
    }

    init(_ drafts: [CommentDraft], note: String = "") {
        comments = drafts.map {
            Stored(id: $0.id, start: $0.comment.line_start, end: $0.comment.line_end, quote: $0.comment.quote,
                   comment: $0.comment.comment, version: $0.version)
        }
        self.note = note.isEmpty ? nil : note
    }

    var drafts: [CommentDraft] {
        comments.map {
            CommentDraft(comment: ReviewComment(lineStart: $0.start, lineEnd: $0.end, quote: $0.quote, comment: $0.comment, id: $0.id),
                         version: $0.version)
        }
    }
}

/// A comment being written or changed: which lines of which version, and what they read.
struct CommentTarget: Identifiable {
    let id: String
    let start: Int
    let end: Int
    let quote: String
    let version: Int?
    var text: String
    var isNew: Bool

    init(id: String, start: Int, end: Int, quote: String, version: Int?, text: String, isNew: Bool) {
        self.id = id
        self.start = start
        self.end = end
        self.quote = quote
        self.version = version
        self.text = text
        self.isNew = isNew
    }

    init(_ draft: CommentDraft) {
        self.init(id: draft.id, start: draft.comment.line_start, end: draft.comment.line_end, quote: draft.comment.quote,
                  version: draft.version, text: draft.comment.comment, isNew: false)
    }

    var lines: String { ArtifactWords.lines(start, end) }
}

/// Cancel for a sheet you write in: while there's something typed, it asks before dropping it, and swiping down
/// doesn't close the sheet.
private struct CancelKeepingWords: ViewModifier {
    let typed: Bool
    let discard: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var asking = false

    func body(content: Content) -> some View {
        content
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { if typed { asking = true } else { dismiss() } }
                        .confirmationDialog("Discard what you typed?", isPresented: $asking, titleVisibility: .visible) {
                            Button("Discard", role: .destructive) {
                                discard()
                                dismiss()
                            }
                            Button("Keep Writing", role: .cancel) {}
                        }
                }
            }
            .interactiveDismissDisabled(typed)
    }
}

private extension View {
    func cancelKeepingWords(_ typed: Bool, discard: @escaping () -> Void = {}) -> some View {
        modifier(CancelKeepingWords(typed: typed, discard: discard))
    }
}

/// Write or change one comment, with the lines it's about above it.
struct CommentSheet: View {
    let target: CommentTarget
    let agentName: String
    /// The newest version: a comment made on an older one says so.
    let newest: Int?
    let save: (String) -> Void
    let delete: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var text: String
    @State private var confirmingDelete = false
    @FocusState private var focused: Bool
    /// Long hints are cut off in a field at the largest text.
    private var big: Bool { typeSize.isAccessibilitySize }

    init(target: CommentTarget, agentName: String, newest: Int?, save: @escaping (String) -> Void, delete: @escaping () -> Void) {
        self.target = target
        self.agentName = agentName
        self.newest = newest
        self.save = save
        self.delete = delete
        _text = State(initialValue: target.text)
    }

    private var clean: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            LKPage {
                VStack(alignment: .leading, spacing: LK.Spacing.md) {
                    ArtifactQuote(lines: target.lines, version: target.version == newest ? nil : target.version,
                                  quote: target.quote.trimmingCharacters(in: .newlines), limit: 6)
                    TextField(big ? "Your comment" : "What should change here?", text: $text, axis: .vertical)
                        .lineLimit(3...10)
                        .focused($focused)
                }
                .lkSoftCard(padding: 16)
                LKSectionNote("Comments wait here until you send them all to \(agentName) together.")
            }
            .toolbar {
                // Up here: over the keyboard it would sit right against Save.
                if !target.isNew {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Delete Comment…", systemImage: "trash", role: .destructive) { confirmingDelete = true }
                            .tint(LK.Palette.danger)
                            .confirmationDialog("Delete this comment?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                                Button("Delete", role: .destructive) {
                                    delete()
                                    dismiss()
                                }
                            } message: {
                                Text("\(agentName) hasn't seen it yet.")
                            }
                    }
                }
            }
            .lkBottomBar {
                LKPrimaryButton(target.isNew ? "Add Comment" : "Save") {
                    save(clean)
                    dismiss()
                }
                .disabled(clean.isEmpty)
            }
            .navigationTitle(target.isNew ? "Comment" : "Edit Comment")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .cancelKeepingWords(target.isNew ? !clean.isEmpty : clean != target.text)
            .onAppear { focused = true }
        }
        .tint(LK.Palette.accent)
    }
}

/// The lines a comment is about: which ones, and what they read.
private struct ArtifactQuote: View {
    let lines: String
    /// The version it was made on, when there's a newer one.
    var version: Int?
    let quote: String
    let limit: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            LKFlow(spacing: 8, lineSpacing: 4) {
                Text(lines).font(LK.Typography.captionStrong).foregroundStyle(KanbanBoard.ocean)
                if let version { LKTag("On version \(version)", symbol: "clock.arrow.circlepath", tint: KanbanBoard.sand) }
            }
            if !quote.isEmpty {
                Text(quote)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(limit)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(LK.Canvas.page, in: RoundedRectangle(cornerRadius: LK.Radius.small, style: .continuous))
            }
        }
    }
}

/// While it's written in, a page's field stays in sight above the page's bottom bar, also as it grows.
private struct StaysAboveBar: ViewModifier {
    /// The field's `.id`.
    let id: String
    let writing: Bool
    let text: String

    func body(content: Content) -> some View {
        ScrollViewReader { scroll in
            content
                .onChange(of: writing) { _, now in
                    guard now else { return }
                    Task {
                        try? await Task.sleep(nanoseconds: 400_000_000)  // the keyboard is up by then
                        withAnimation(.snappy) { scroll.scrollTo(id, anchor: .bottom) }
                    }
                }
                .onChange(of: text) { _, _ in
                    if writing { scroll.scrollTo(id, anchor: .bottom) }
                }
        }
    }
}

/// Every comment, an optional note, and Send: one structured message to the agent.
struct ReviewSheet: View {
    let title: String
    let agentName: String
    let newest: Int
    @Binding var comments: [CommentDraft]
    /// Kept by the viewer: it's still here after Back, or after changing a comment.
    @Binding var note: String
    let send: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    /// A comment being changed, over the review, so closing it comes back here.
    @State private var changing: CommentTarget?
    @State private var sending = false
    @State private var pendingDelete: CommentDraft?
    @FocusState private var writingNote: Bool

    var body: some View {
        NavigationStack {
            LKPage {
                if comments.isEmpty {
                    LKEmpty("No Comments Left", "Tap a line to comment on it.", symbol: "text.bubble")
                } else {
                    LKSectionNote("Tap one to change it. \(agentName) gets them all in one message.")
                    ForEach(comments) { comment in card(comment) }
                    TextField(typeSize.isAccessibilitySize ? "A note (optional)" : "Anything about it as a whole? (optional)",
                              text: $note, axis: .vertical)
                        .lineLimit(2...6)
                        .focused($writingNote)
                        .lkSoftCard(padding: 16)
                        .id("note")
                }
            }
            .lkBottomBar {
                if !comments.isEmpty {
                    LKPrimaryButton(sending ? "Sending…" : "Send to \(agentName)", systemImage: "paperplane.fill") {
                        sending = true
                        Task {
                            await send()
                            sending = false
                            dismiss()
                        }
                    }
                    .disabled(sending)
                }
            }
            .modifier(StaysAboveBar(id: "note", writing: writingNote, text: note))
            .sheet(item: $changing) { target in
                CommentSheet(target: target, agentName: agentName, newest: newest) { text in
                    comments.keep(target, text: text)
                } delete: {
                    comments.removeAll { $0.id == target.id }
                }
                .presentationDetents([.medium, .large])
            }
            .alert("Delete this comment?", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                   presenting: pendingDelete) { comment in
                Button("Delete", role: .destructive) { comments.removeAll { $0.id == comment.id } }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("\(agentName) hasn't seen it yet.")
            }
            .navigationTitle(comments.isEmpty ? "Your Comments" : ArtifactWords.comments(comments.count))
            .navigationSubtitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Back") { dismiss() } } }
        }
        .tint(LK.Palette.accent)
    }

    private func card(_ draft: CommentDraft) -> some View {
        HStack(alignment: .top, spacing: LK.Spacing.xs) {
            Button { changing = CommentTarget(draft) } label: {
                VStack(alignment: .leading, spacing: LK.Spacing.sm) {
                    ArtifactQuote(lines: draft.comment.lines, version: draft.madeOn(otherThan: newest),
                                  quote: draft.comment.quote.split(separator: "\n").first?.trimmingCharacters(in: .whitespaces) ?? "",
                                  limit: 1)
                    Text(draft.comment.comment).foregroundStyle(.primary).multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Changes it")
            Button { pendingDelete = draft } label: {
                Image(systemName: "trash").foregroundStyle(.secondary)
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, -12)
            .padding(.trailing, -10)
            .accessibilityLabel("Delete the comment on \(draft.comment.lines.lowercased())")
        }
        .lkSoftCard(padding: 16)
        .contextMenu {
            Button("Change", systemImage: "pencil") { changing = CommentTarget(draft) }
            Button("Delete…", systemImage: "trash", role: .destructive) { pendingDelete = draft }
        }
    }
}

private struct SharedFile: Identifiable {
    let url: URL
    var id: String { url.path }
}

/// "Edit Myself": the text or code; Save makes a new version by you.
struct ArtifactEditor: View {
    let detail: ArtifactDetail
    @StateObject private var version: ArtifactSaving
    /// The version it became.
    let saved: (Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var saving = false
    @State private var failure: String?
    @State private var confirmingDiscard = false

    /// What the code editor colours it as (nil: a document or text, edited as prose).
    private var codeLanguage: String? {
        switch detail.kind {
        case "code": return detail.language ?? ""
        case "html": return "html"
        case "svg": return "xml"
        default: return nil
        }
    }

    init(detail: ArtifactDetail, saving: @autoclosure @escaping () -> ArtifactSaving, saved: @escaping (Int) -> Void) {
        self.detail = detail
        self.saved = saved
        _version = StateObject(wrappedValue: saving())
        _text = State(initialValue: detail.content)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if version.conflict { conflictCard }
                if let failure {
                    LKNotice(.warning, failure).padding(LK.Spacing.lg)
                }
                if let language = codeLanguage {
                    // Code, web pages and images: the code editor (colours, coding keys).
                    CodeEditorView(text: $text, language: language)
                        .ignoresSafeArea(.container, edges: .bottom)
                } else {
                    TextEditor(text: $text)
                        .font(LK.Typography.body)
                        .scrollContentBackground(.hidden)
                        .padding(.horizontal, LK.Spacing.sm)
                        .background(LK.Canvas.card, in: RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous))
                        .padding(.horizontal, LK.Spacing.lg)
                        .padding(.bottom, LK.Spacing.sm)
                }
            }
            .background(LK.Canvas.page.ignoresSafeArea())
            .navigationTitle("Edit \(detail.title)")
            .navigationSubtitle(version.conflict ? "Not saved yet" : "Saves as version \(detail.version + 1)")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if text == detail.content { dismiss() } else { confirmingDiscard = true }
                    }
                    .disabled(saving)
                    .confirmationDialog("Discard your changes?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
                        Button("Discard Changes", role: .destructive) { dismiss() }
                        Button("Keep Editing", role: .cancel) {}
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save { try await version.save(text) } }
                    // With a newer version there, only the choice on the card saves.
                    .disabled(saving || version.conflict || text == detail.content || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .interactiveDismissDisabled(text != detail.content)
        }
    }

    /// Someone else saved a version while this was open.
    private var conflictCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: LK.Spacing.sm) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(LK.Palette.warning).accessibilityHidden(true)
                Text(version.newer.map { "Version \($0) came in meanwhile" } ?? "A newer version came in meanwhile")
            }
            .font(LK.Typography.subheadline.weight(.semibold))
            Text("Your text is still here. If you save it as the newest, the other version stays under Versions.")
                .font(LK.Typography.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            LKPillButton(saving ? "Saving…" : "Save Mine as Newest", filled: true) { save { try await version.saveAsNewest(text) } }
                .disabled(saving)
        }
        .floatingCard(tint: LK.Palette.warning)
    }

    private func save(_ send: @escaping () async throws -> Int?) {
        guard !saving else { return }
        saving = true
        failure = nil
        Task {
            defer { saving = false }
            do {
                guard let became = try await send() else { return }  // the card says why
                saved(became)
                dismiss()
            } catch {
                failure = "Couldn't save: \(error.localizedDescription)"
            }
        }
    }
}

/// "Ask to Change": your request goes to the agent as your message, about this artifact.
struct AskToChangeSheet: View {
    let title: String
    let agentName: String
    /// Kept by the viewer until it's sent or discarded.
    @Binding var request: String
    let send: (String) async -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @FocusState private var focused: Bool

    private var clean: String { request.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            LKPage {
                TextField(typeSize.isAccessibilitySize ? "What to change" : "e.g. Make the chart blue and add a total",
                          text: $request, axis: .vertical)
                    .lineLimit(4...10)
                    .focused($focused)
                    .lkSoftCard(padding: 16)
                LKSectionNote("\(agentName) gets it as your message. The change comes back as a new version.")
            }
            .lkBottomBar {
                LKPrimaryButton("Send to \(agentName)", systemImage: "paperplane.fill") {
                    let text = request
                    request = ""
                    Task {
                        dismiss()
                        await send(text)
                    }
                }
                .disabled(clean.isEmpty)
            }
            .navigationTitle("Ask to Change")
            .navigationSubtitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .cancelKeepingWords(!clean.isEmpty) { request = "" }
            .onAppear { focused = true }
        }
        .tint(LK.Palette.accent)
    }
}

// MARK: - An agent's list

/// What the list and the viewer say, and how the list is searched, narrowed and grouped.
enum ArtifactWords {
    static func lines(_ start: Int, _ end: Int) -> String { start == end ? "Line \(start)" : "Lines \(start)–\(end)" }

    static func comments(_ count: Int) -> String { "\(count) comment\(count == 1 ? "" : "s")" }

    /// The note for the whole review with which version the comments were made on, as a fact: the plugin names the
    /// newest one, which may not be it. Comments from an older Lekora didn't keep theirs.
    static func reviewNote(_ note: String, on drafts: [CommentDraft]) -> String {
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let versions = Set(drafts.compactMap(\.version)).sorted()
        guard !versions.isEmpty else { return note }
        let every = versions.count == 1 && drafts.allSatisfy { $0.version != nil }
        let fact = every ? "version \(versions[0])" : versions.map { version in
            "version \(version) (" + drafts.filter { $0.version == version }.map { $0.comment.lines.lowercased() }.joined(separator: ", ") + ")"
        }.joined(separator: " and ")
        return (note.isEmpty ? "" : note + "\n\n") + "Comments made on \(fact)."
    }

    /// "By you · Today 4:42 PM"
    static func madeBy(_ version: ArtifactVersionInfo, agentName: String, now: Date = Date()) -> String {
        var parts = [version.author == "user" ? "By you" : "By \(agentName)"]
        if let at = date(version.created_at) { parts.append(LKTime.separatorLabel(at, now: now)) }
        return parts.joined(separator: " · ")
    }

    /// With or without fractions of a second.
    static func date(_ text: String?) -> Date? {
        guard let text else { return nil }
        return (try? Date(text, strategy: .iso8601)) ?? (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }
}

enum ArtifactList {
    struct Kind: Equatable, Identifiable {
        let id: String
        let title: String
        let count: Int
    }

    private static let order: [(id: String, title: String)] = [
        ("html", "Web Pages"), ("markdown", "Documents"), ("code", "Code"), ("svg", "Images"),
        ("mermaid", "Diagrams"), ("react", "Interactive"), ("text", "Text"),
    ]

    /// A kind the app doesn't know shows as text (like `ArtifactRendering.kindName`).
    static func kind(_ artifact: ArtifactCard) -> String {
        order.contains { $0.id == artifact.kind } ? artifact.kind : "text"
    }

    /// The kinds there are, to choose from; none when they're all the same.
    static func kinds(_ artifacts: [ArtifactCard]) -> [Kind] {
        let counts = Dictionary(grouping: artifacts, by: kind).mapValues(\.count)
        guard counts.count > 1 else { return [] }
        return order.compactMap { entry in counts[entry.id].map { Kind(id: entry.id, title: entry.title, count: $0) } }
    }

    /// Of one kind (nil: all), with every searched word in the title or the kind ("web page", "Python").
    static func matching(_ artifacts: [ArtifactCard], words: String, kind chosen: String? = nil) -> [ArtifactCard] {
        let words = words.split(whereSeparator: \.isWhitespace).map(String.init)
        return artifacts.filter { artifact in
            guard chosen == nil || kind(artifact) == chosen else { return false }
            let plural = order.first { $0.id == kind(artifact) }?.title ?? ""
            let text = [artifact.title, ArtifactRendering.kindName(artifact.kind, language: artifact.language), plural,
                        artifact.language ?? ""].joined(separator: " ")
            return words.allSatisfy { text.localizedStandardContains($0) }
        }
    }

    /// "4:42 PM", "Tuesday", "Oct 3, 2026"; with the version once it has changed.
    static func when(_ artifact: ArtifactCard, now: Date = Date()) -> String {
        [ArtifactWords.date(artifact.updated_at).map { LKTime.listLabel($0, now: now) },
         artifact.version > 1 ? "v\(artifact.version)" : nil].compactMap { $0 }.joined(separator: " · ")
    }

    static func tint(_ kind: String) -> Color {
        switch kind {
        case "html": return KanbanBoard.ocean
        case "markdown": return KanbanBoard.sand
        case "code": return KanbanBoard.plum
        case "svg": return LK.Palette.warm
        case "mermaid": return LK.Palette.accent
        default: return KanbanBoard.slate
        }
    }
}

/// Everything an agent made, as cards with a small picture, by day (docs/artifacts.md): search, and chips to
/// see one kind.
struct ArtifactsListView: View {
    @ObservedObject var gateway: GatewayClient
    let profileId: String
    let agentName: String
    @State private var artifacts: [ArtifactCard]?
    @State private var failure: String?
    @State private var opened: ArtifactCard?
    @State private var query = ""
    @State private var chosen: String?
    @State private var toast: LKToast?
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var words: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var connected: Bool {
        if case .connected = gateway.state { return true }
        return false
    }

    var body: some View {
        content
            .background(LK.Canvas.page.ignoresSafeArea())
            .navigationTitle("Artifacts")
            .navigationSubtitle(agentName)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .task { if artifacts == nil { await load() } }
            .onChange(of: connected) { _, now in
                guard now else { return }
                #if canImport(UIKit)
                ArtifactPreviews.shared.tryAgain()
                #endif
                Task { await load() }
            }
            // One changed (the agent, another phone, you): its card moves to the top.
            .onChange(of: gateway.artifactVersions) { _, _ in Task { await load() } }
            .sensoryFeedback(.selection, trigger: chosen)
            .lkToast($toast)
            #if os(iOS)
            .fullScreenCover(item: $opened) { artifact in
                ArtifactViewer(gateway: gateway, profileId: profileId, artifactId: artifact.artifact_id, agentName: agentName,
                               title: artifact.title)
            }
            #endif
    }

    @ViewBuilder
    private var content: some View {
        if let artifacts, !artifacts.isEmpty {
            let kinds = ArtifactList.kinds(artifacts)
            // The kind chosen may be gone after a refresh.
            let kind = kinds.contains { $0.id == chosen } ? chosen : nil
            VStack(spacing: 0) {
                LKSearchField("Search \(agentName)'s artifacts", text: $query)
                    .padding(.horizontal, LK.Spacing.lg)
                    .padding(.bottom, LK.Spacing.xs)
                if !kinds.isEmpty { chips(kinds, all: artifacts.count, chosen: kind) }
                LKPage { cards(ArtifactList.matching(artifacts, words: words, kind: kind), narrowed: kind != nil) }
                    .refreshable { await load() }
            }
        } else {
            LKPage {
                if artifacts != nil {
                    LKEmpty("Nothing Yet", "When \(agentName) makes a web page, document, picture or code for you, it's kept here.",
                            symbol: "square.on.square", tint: KanbanBoard.plum)
                } else if !connected {
                    LKEmpty.notConnected("What \(agentName) made is", gateway.savedHost?.instanceName)
                } else if let failure {
                    LKEmpty.failed("Couldn't Load the Artifacts", failure) {
                        self.failure = nil
                        Task { await load() }
                    }
                } else {
                    LKLoading()
                }
            }
            .refreshable { await load() }
        }
    }

    private func chips(_ kinds: [ArtifactList.Kind], all: Int, chosen kind: String?) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                LKChip(title: "All", count: all, selected: kind == nil) { choose(nil) }
                ForEach(kinds) { entry in
                    LKChip(symbol: ArtifactRendering.symbol(entry.id), tint: ArtifactList.tint(entry.id), title: entry.title,
                           count: entry.count, selected: kind == entry.id) { choose(kind == entry.id ? nil : entry.id) }
                }
            }
            .padding(.horizontal, LK.Spacing.lg)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
    }

    private func choose(_ kind: String?) {
        withAnimation(LK.Motion.respecting(reduceMotion, LK.Motion.snap)) { chosen = kind }
    }

    @ViewBuilder
    private func cards(_ shown: [ArtifactCard], narrowed: Bool) -> some View {
        if shown.isEmpty {
            LKEmpty("No artifacts with “\(words)”", narrowed ? "Lekora looked in this kind only." : "Lekora looks in names and kinds.",
                    symbol: "magnifyingglass", button: narrowed ? "Search All Kinds" : nil) { choose(nil) }
        }
        ForEach(LKHomeFeed.sections(shown, date: { ArtifactWords.date($0.updated_at) })) { section in
            LKDayHeader(section.title)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: LK.Spacing.md, alignment: .top),
                                     count: typeSize >= .xxxLarge ? 1 : 2), spacing: LK.Spacing.md) {
                ForEach(section.items) { artifact in card(artifact) }
            }
        }
    }

    private func card(_ artifact: ArtifactCard) -> some View {
        Button {
            LKKeyboard.dismiss()
            opened = artifact
        } label: {
            ArtifactTile(artifact: artifact, gateway: gateway, profileId: profileId, connected: connected)
        }
        .buttonStyle(.lkPressable)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([artifact.title, ArtifactRendering.kindName(artifact.kind, language: artifact.language),
                             ArtifactList.when(artifact)].filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityHint("Opens it")
        .accessibilityAddTraits(.isButton)
    }

    private func load() async {
        do {
            artifacts = try await gateway.artifacts(for: profileId)
            failure = nil
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            if artifacts == nil {
                failure = error.localizedDescription
            } else {
                toast = LKToast(text: "Couldn't refresh: \(error.localizedDescription)")
            }
        }
    }
}

/// One artifact in the list: its picture, its name, what it is and when it changed.
private struct ArtifactTile: View {
    let artifact: ArtifactCard
    let gateway: GatewayClient
    let profileId: String
    let connected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            #if canImport(UIKit)
            // The picture's own shape, so nothing at its sides is cut off.
            Color.clear
                .aspectRatio(ArtifactPreviews.size.width / ArtifactPreviews.size.height, contentMode: .fit)
                .overlay { ArtifactThumbnail(card: artifact, gateway: gateway, profileId: profileId, connected: connected) }
                .clipped()
                .allowsHitTesting(false)
            Divider()
            #endif
            VStack(alignment: .leading, spacing: 3) {
                Text(artifact.title)
                    .font(LK.Typography.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                HStack(spacing: 5) {
                    Image(systemName: ArtifactRendering.symbol(artifact.kind)).imageScale(.small)
                        .foregroundStyle(ArtifactList.tint(ArtifactList.kind(artifact)))
                    Text(ArtifactRendering.kindName(artifact.kind, language: artifact.language)).lineLimit(1)
                }
                .font(LK.Typography.caption)
                .foregroundStyle(.secondary)
                Text(ArtifactList.when(artifact)).font(LK.Typography.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(12)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipShape(RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous))
        .lkSoftCard(padding: 0)
    }
}

/// A review you sent (comments on an artifact's lines), on your side of the chat.
struct LKReviewCard: View {
    let artifact: ArtifactCard?
    let comments: [ReviewComment]
    let open: () -> Void
    @State private var expanded = false

    private var shown: [ReviewComment] { expanded ? comments : Array(comments.prefix(3)) }

    private var title: some View {
        Label("Review of \(artifact?.title ?? "an artifact") · \(comments.count) comment\(comments.count == 1 ? "" : "s")",
              systemImage: "text.bubble")
            .font(LK.Typography.subheadline.weight(.semibold))
            .multilineTextAlignment(.leading)
    }

    var body: some View {
        HStack {
            Spacer(minLength: LK.Size.bubbleSideMargin)
            VStack(alignment: .leading, spacing: LK.Spacing.xs) {
                if artifact == nil {
                    title  // nothing to open
                } else {
                    Button(action: open) { title }.buttonStyle(.plain)
                }
                ForEach(shown) { comment in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(comment.lines).font(LK.Typography.caption.weight(.semibold)).opacity(0.75)
                        Text(comment.comment).font(LK.Typography.subheadline)
                    }
                }
                if comments.count > 3 {
                    Button(expanded ? "Show Fewer" : "Show All \(comments.count)") {
                        withAnimation { expanded.toggle() }
                    }
                    .font(LK.Typography.caption.weight(.semibold))
                    .buttonStyle(.plain)
                    .opacity(0.85)
                }
            }
            .foregroundStyle(LK.Palette.onAccent)
            .padding(LK.Spacing.sm)
            .frame(maxWidth: 300, alignment: .leading)
            .background(LK.Surface.accent, in: RoundedRectangle(cornerRadius: LK.Radius.bubble, style: .continuous))
            .accessibilityElement(children: .combine)
        }
    }
}
