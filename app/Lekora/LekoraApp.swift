import SwiftUI

#if os(iOS)
@main
#endif
public struct LekoraApp: App {
    @StateObject private var hosts = HostsModel()
    @Environment(\.scenePhase) private var scenePhase

    public init() {}

    public var body: some Scene {
        WindowGroup {
            ContentView(hosts: hosts)
                // The brand teal for every system control (docs/home-feed.md).
                .tint(LK.Palette.accent)
                .onOpenURL { url in
                    handleIncomingURL(url)
                }
                .task {
                    // Launch: go straight back to every paired computer, skipping the wizard.
                    await hosts.resumeAll()
                }
                .onChange(of: scenePhase) { _, newPhase in
                    // iOS drops the sockets while the app is in the background.
                    // resumeSavedSession does nothing if already connected or connecting.
                    if newPhase == .active {
                        Task { await hosts.resumeAll() }
                    } else if newPhase == .background {
                        hosts.saveCachesNow()
                    }
                }
        }
    }

    private func handleIncomingURL(_ url: URL) {
        guard url.scheme == "lekora-pair" else { return }
        hosts.handlePairingPayload(url.absoluteString)
    }
}

/// No computer yet: the setup wizard. One computer: as before (its agents, or choosing
/// agents, or reconnecting). Several: the agents list, which copes with any of them
/// being offline (docs/multiple-instances.md).
public struct ContentView: View {
    @ObservedObject public var hosts: HostsModel

    public init(hosts: HostsModel) {
        self.hosts = hosts
    }

    /// The agents list. Always the same branch below, so adding a second computer (or a
    /// reconnect) keeps the open chat and sheets.
    private var showsAgents: Bool {
        if hosts.hasSeveral { return true }
        guard let gateway = hosts.clients.first else { return false }
        switch gateway.state {
        case .connected:
            return !gateway.needsProfileChoice
        default:
            // Not reachable right now (the gateway restarting, no network): stay in the chats,
            // reconnecting in the background. Only a lost pairing goes to the reconnect screen.
            return gateway.canWorkOffline
        }
    }

    /// Choosing agents at the end of setup. A connection that blinks leaves the page as it is; once
    /// reconnecting fails, that's shown instead (what was filled in is kept, `setupDraft`).
    private func showsSetup(_ gateway: GatewayClient) -> Bool {
        switch gateway.state {
        case .connected: return true
        case .error: return false
        default: return gateway.setupDraft != nil && !gateway.lastTryFailed
        }
    }

    @State private var toast: LKToast?
    private var news: String? { hosts.clients.lazy.compactMap(\.news).first }

    public var body: some View {
        Group {
            if showsAgents {
                AgentsHomeView(hosts: hosts)
            } else if let gateway = hosts.clients.first, showsSetup(gateway) {
                ChooseProfilesView(gateway: gateway, mode: .setup)
            } else if let gateway = hosts.clients.first, let host = gateway.savedHost {
                ReconnectingView(gateway: gateway, host: host)
            } else {
                SetupWizardView(gateway: hosts.pairing, notice: hosts.notice)
            }
        }
        // What happened by itself (an open group deleted elsewhere), whatever page is open now.
        .lkToast($toast, above: 84)
        .onChange(of: news, initial: true) { _, news in
            guard let news else { return }
            toast = LKToast(text: news)
            for client in hosts.clients where client.news == news { client.news = nil }
        }
    }
}
