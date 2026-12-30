import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

#if os(iOS)
@main
#endif
public struct LekoraApp: App {
    @StateObject private var hosts = HostsModel()
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var appLock = AppLock.shared

    public init() {}

    public var body: some Scene {
        WindowGroup {
            ContentView(hosts: hosts)
                // The brand teal for every system control (docs/home-feed.md).
                .tint(LK.Palette.accent)
                // App Lock: the lock screen and the app switcher's cover (docs/app-lock.md).
                .modifier(AppLocked(lock: appLock))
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
        hosts.openedPairingLink(url.absoluteString)
    }
}

/// The question an opened pairing link asks (`HostsModel.question`).
private struct AsksBeforePairing: ViewModifier {
    @ObservedObject var hosts: HostsModel
    /// A link opened while Lekora is locked waits for it to be unlocked.
    @ObservedObject private var appLock = AppLock.shared

    #if canImport(UIKit)
    @State private var shown: UIAlertController?
    @State private var shownFor: UUID?

    private struct Asking: Equatable { let question: UUID?; let locked: Bool }

    func body(content: Content) -> some View {
        content.task(id: Asking(question: hosts.question?.id, locked: appLock.isLocked)) {
            guard !appLock.isLocked, let question = hosts.question else { return }
            // Already up (Lekora was locked and unlocked over it).
            if shownFor == question.id, shown?.presentingViewController != nil { return }
            await ask(question)
        }
    }

    /// Above whatever is open. A SwiftUI alert here wouldn't show while a sheet or a call is up.
    private func ask(_ question: PairingQuestion) async {
        shown?.presentingViewController?.dismiss(animated: false)  // an older link's question
        let alert = UIAlertController(title: question.title, message: question.message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in
            hosts.answer(question, connect: false)
        })
        alert.addAction(UIAlertAction(title: question.action, style: question.replaces == nil ? .default : .destructive) { _ in
            hosts.answer(question, connect: true)
        })
        // Lekora may just be opening, or a page may still be moving: at most 5 s.
        for _ in 0..<50 {
            if let top = Self.top() {
                shown = alert
                shownFor = question.id
                top.present(alert, animated: true)
                return
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
            if Task.isCancelled { return }  // a newer link: it asks now
        }
        hosts.answer(question, connect: false)  // couldn't ask, so nothing is connected
    }

    /// The page or sheet in front; nil while it's still coming or going.
    private static func top() -> UIViewController? {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap { $0.windows }
        // Never on the lock screen's window.
        let app = windows.filter { !($0 is AppLockWindow) }
        guard var top = (app.first { $0.isKeyWindow } ?? app.first)?.rootViewController else { return nil }
        while let next = top.presentedViewController { top = next }
        return top.isBeingPresented || top.isBeingDismissed ? nil : top
    }
    #else
    func body(content: Content) -> some View {
        content.alert(hosts.question?.title ?? "",
                      isPresented: Binding(get: { hosts.question != nil && !appLock.isLocked }, set: { _ in }),
                      presenting: hosts.question) { question in
            Button("Cancel", role: .cancel) { hosts.answer(question, connect: false) }
            Button(question.action) { hosts.answer(question, connect: true) }
        } message: { question in
            Text(question.message)
        }
    }
    #endif
}

/// No computer yet: the setup wizard, and its pages after pairing until they're done. One computer: as before (its agents, or choosing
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
            if !hosts.hasSeveral, let gateway = hosts.clients.first, gateway.isSettingUp {
                SetupPagesView(gateway: gateway)
            } else if showsAgents {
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
        .modifier(AsksBeforePairing(hosts: hosts))
        .onChange(of: news, initial: true) { _, news in
            guard let news else { return }
            toast = LKToast(text: news)
            for client in hosts.clients where client.news == news { client.news = nil }
        }
    }
}
