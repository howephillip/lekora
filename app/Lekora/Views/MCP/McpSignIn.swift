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
    /// Back from the sign-in page with no connection: it goes on when there is one.
    @State private var waiting = false
    /// Whether this agent was signed in before, asked while the sign-in page is open.
    @State private var before: Task<Bool?, Never>?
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

    private var label: String { waiting ? "Reconnecting…" : working ? "Signing In…" : title }

    @ViewBuilder
    private var button: some View {
        if wide {
            Button { Task { await signIn() } } label: {
                HStack(spacing: LK.Spacing.sm) {
                    if working { ProgressView().tint(LK.Palette.onAccent) }
                    Text(label)
                }
                .font(LK.Typography.headline)
                .foregroundStyle(LK.Palette.onAccent)
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .tint(LK.Palette.accent)
            .controlSize(.large)
        } else {
            LKPillButton(label, systemImage: "person.badge.key.fill", filled: true) {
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
                    lookBefore()
                    loopback = LoopbackSignIn(flowId: flowId, url: address)
                    return
                }
                return finished(started)
            }
            guard let address = started.authorization_url.flatMap(URL.init(string:)), let flowId = started.flow_id else {
                return finished(started)
            }
            lookBefore()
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

    private func lookBefore() {
        before = Task { await McpReturn.signedIn(name, profileId, gateway) }
    }

    private func finish(_ flowId: String, _ callback: URL) async {
        finished(await McpReturn.finish(flowId, callback, name: name, for: profileId, on: gateway, before: before) { waiting = $0 })
        waiting = false
    }

    private func finished(_ result: McpSignIn) {
        working = false
        done(result)
    }
}

/// Handing the sign-in page's return to Hermes. The connection is often down right then (the app was in the
/// background), while the plugin still holds the sign-in: so this waits for it and tries again.
/// What the page returned is never shown, kept or logged.
@MainActor
enum McpReturn {
    /// `before`: whether the agent was signed in already, before this one was handed over (nil: not known).
    static func finish(_ flowId: String, _ callback: URL, name: String, for profileId: String, on gateway: GatewayClient,
                       before: Task<Bool?, Never>? = nil, patience: TimeInterval = 120, pause: Duration = .seconds(1), waiting: (Bool) -> Void = { _ in }) async -> McpSignIn {
        func failed(_ words: String) -> McpSignIn {
            McpSignIn(flow_id: flowId, status: "error", authorization_url: nil, error: words, tools: nil)
        }
        let until = Date().addingTimeInterval(patience)
        /// An earlier try's reply was lost: Hermes may have finished it then.
        var lost = false
        while true {
            waiting(!gateway.isOnline)
            while !gateway.isOnline {
                guard Date() < until, gateway.savedHost != nil else {
                    return failed("Lekora couldn't reach your Hermes instance in time. Once it's connected, sign in again.")
                }
                await gateway.resumeSavedSession()
                if !gateway.isOnline { try? await Task.sleep(for: pause) }
            }
            waiting(false)
            do {
                return try await gateway.finishMcpSignIn(flowId, callback: callback)
            } catch {
                if OneAdd.replyLost(error), Date() < until {
                    lost = true
                    try? await Task.sleep(for: pause)
                    continue
                }
                guard lost || OneAdd.replyLost(error) else { return failed(error.localizedDescription) }
                // An older sign-in says nothing about this one.
                if lost, await before?.value == false, await becameSignedIn(name, profileId, gateway, pause) {
                    return McpSignIn(flow_id: flowId, status: "approved", authorization_url: nil, error: nil, tools: nil)
                }
                return failed("The connection dropped before Hermes answered, so Lekora can't tell whether you're signed in. Test Connection on the server's page shows it.")
            }
        }
    }

    /// An older plugin forgets a sign-in it finished, so the server itself says whether it worked.
    private static func becameSignedIn(_ name: String, _ profileId: String, _ gateway: GatewayClient, _ pause: Duration) async -> Bool {
        for _ in 0..<5 {
            if await signedIn(name, profileId, gateway) == true { return true }
            try? await Task.sleep(for: pause)
        }
        return false
    }

    /// nil when it can't be told: no answer, or a server this agent doesn't have.
    static func signedIn(_ name: String, _ profileId: String, _ gateway: GatewayClient) async -> Bool? {
        guard let servers = try? await gateway.mcpServers(), let server = servers.first(where: { $0.name == name }) else { return nil }
        return server.agents.first { $0.profile_id == profileId }?.signed_in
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
