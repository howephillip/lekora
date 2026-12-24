import SwiftUI
import AuthenticationServices
import WebKit

// MARK: - Signing in (OAuth), on the phone

/// Signs an agent in to a server: the system sign-in sheet, returning to lekora://mcp-oauth; if the
/// service refuses that address, an in-app browser that catches its return to 127.0.0.1 instead.
/// Hermes checks the result and keeps the sign-in on the instance (docs/mcp.md).
struct McpSignInButton: View {
    @ObservedObject var gateway: GatewayClient
    let name: String
    let profileId: String
    var shareWith: [String] = []
    var title = "Sign In"
    /// The page's main button, across the bottom; else a small one on a card.
    var wide = false
    let done: (McpSignIn) -> Void

    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    @State private var working = false
    @State private var loopback: LoopbackSignIn?

    static let appReturn = "lekora://mcp-oauth"
    static let loopbackReturn = "http://127.0.0.1:53682/callback"

    var body: some View {
        button
        .disabled(working)
        .sheet(item: $loopback) { pending in
            NavigationStack {
                LoopbackSignInView(url: pending.url) { callback in
                    loopback = nil
                    Task { await finish(pending.flowId, callback) }
                }
                .navigationTitle("Sign In")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") {
                            loopback = nil
                            Task { await gateway.cancelMcpSignIn(pending.flowId) }
                            working = false
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var button: some View {
        if wide {
            Button { Task { await signIn() } } label: {
                HStack(spacing: LK.Spacing.sm) {
                    if working { ProgressView().tint(LK.Palette.onAccent) }
                    Text(working ? "Signing In…" : title)
                }
                .font(LK.Typography.headline)
                .foregroundStyle(LK.Palette.onAccent)
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .tint(LK.Palette.accent)
            .controlSize(.large)
        } else {
            LKPillButton(working ? "Signing In…" : title, systemImage: "person.badge.key.fill", filled: true) {
                Task { await signIn() }
            }
        }
    }

    private func signIn() async {
        working = true
        do {
            var started = try await gateway.startMcpSignIn(name, for: profileId, redirect: Self.appReturn, shareWith: shareWith)
            if started.status == "approved" { return finished(started) }
            if started.status == "error" || started.authorization_url == nil {
                // Some services only accept a return to this machine's own address.
                started = try await gateway.startMcpSignIn(name, for: profileId, redirect: Self.loopbackReturn, shareWith: shareWith)
                if let address = started.authorization_url.flatMap(URL.init(string:)), let flowId = started.flow_id {
                    loopback = LoopbackSignIn(flowId: flowId, url: address)
                    return
                }
                return finished(started)
            }
            guard let address = started.authorization_url.flatMap(URL.init(string:)), let flowId = started.flow_id else {
                return finished(started)
            }
            do {
                let callback = try await webAuthenticationSession.authenticate(using: address, callbackURLScheme: "lekora",
                                                                               preferredBrowserSession: .shared)
                await finish(flowId, callback)
            } catch {
                await gateway.cancelMcpSignIn(flowId)
                working = false
            }
        } catch {
            finished(McpSignIn(flow_id: nil, status: "error", authorization_url: nil, error: error.localizedDescription, tools: nil))
        }
    }

    private func finish(_ flowId: String, _ callback: URL) async {
        do {
            finished(try await gateway.finishMcpSignIn(flowId, callback: callback))
        } catch {
            finished(McpSignIn(flow_id: flowId, status: "error", authorization_url: nil, error: error.localizedDescription, tools: nil))
        }
    }

    private func finished(_ result: McpSignIn) {
        working = false
        done(result)
    }
}

struct LoopbackSignIn: Identifiable {
    let flowId: String
    let url: URL
    var id: String { flowId }
}

/// An in-app browser for services that only return to 127.0.0.1: that return is caught here, never loaded.
struct LoopbackSignInView: UIViewRepresentable {
    let url: URL
    let returned: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(returned: returned) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.load(URLRequest(url: url))
        return view
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let returned: (URL) -> Void
        private var done = false
        init(returned: @escaping (URL) -> Void) { self.returned = returned }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            if let url = navigationAction.request.url, url.host == "127.0.0.1", url.path.hasPrefix("/callback") {
                decisionHandler(.cancel)
                if !done {
                    done = true
                    returned(url)
                }
                return
            }
            decisionHandler(.allow)
        }
    }
}
