import SwiftUI

/// Shown while a paired host is being reconnected, or when it can't be reached.
/// Keeps the pairing so the user isn't pushed into re-pairing over a network blip.
public struct ReconnectingView: View {
    @ObservedObject public var gateway: GatewayClient
    public let host: SavedHost

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmingForget = false
    /// It has failed at least once here: Try Again keeps its place while trying.
    @State private var failed = false
    /// This try is taking a while.
    @State private var slow = false

    public init(gateway: GatewayClient, host: SavedHost) {
        self.gateway = gateway
        self.host = host
    }

    private var isWorking: Bool { InstanceWords.health(gateway.state) == .connecting }

    public var body: some View {
        let trouble = ReconnectWords.trouble(gateway.state, name: host.instanceName)
        LKPage {
            hero
            if let trouble {
                troubleCard(trouble)
            } else {
                Text(ReconnectWords.looking(slow: slow))
                    .font(LK.Typography.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }
            // Not during the moment a normal reconnect takes.
            if trouble != nil || failed || slow { forgetButton }
        }
        .scrollBounceBehavior(.basedOnSize)
        .animation(LK.Motion.respecting(reduceMotion, LK.Motion.appear), value: gateway.state)
        .animation(LK.Motion.respecting(reduceMotion, LK.Motion.appear), value: slow)
        .onChange(of: trouble?.title) { _, title in
            if let title { LKSpoken.now(title) }
        }
        .lkBottomBar {
            if failed || trouble != nil {
                LKPrimaryButton(isWorking ? "Trying…" : "Try Again", systemImage: "arrow.clockwise") {
                    Task { await gateway.resumeSavedSession() }
                }
                .disabled(isWorking)
            }
        }
        .task(id: isWorking) {
            slow = false
            guard isWorking else {
                if case .error = gateway.state { failed = true }
                return
            }
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if !Task.isCancelled { slow = true }
        }
        .overlay {
            if gateway.isForgetting {
                LKBlockingProgress("Forgetting \(host.instanceName)…")
            }
        }
    }

    private var forgetButton: some View {
        LKSecondaryButton("Forget This Instance…", systemImage: "xmark.circle", role: .destructive) { confirmingForget = true }
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)  // stays a button
            // On the button, so the question points at it.
            .confirmationDialog(
                "Forget \(host.instanceName)?",
                isPresented: $confirmingForget,
                titleVisibility: .visible
            ) {
                Button("Disconnect and Forget", role: .destructive) {
                    Task { await gateway.forgetHost() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This iPhone will stop connecting to it and ask it to remove this iPhone from its device list. To connect again you'll need a new pairing code from that Hermes instance." + gateway.forgetWarning)
            }
            .padding(.top, LK.Spacing.xl)
    }

    /// Which instance, and whether it's being reached.
    private var hero: some View {
        let tint = isWorking ? LK.Palette.accent : LK.Palette.warning
        return VStack(spacing: LK.Spacing.sm) {
            Image(systemName: isWorking ? "antenna.radiowaves.left.and.right" : "wifi.slash")
                .font(.system(size: 36, weight: .semibold))
                .foregroundStyle(tint)
                .symbolEffect(.variableColor.iterative, isActive: isWorking && !reduceMotion)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 96, height: 96)
                .background(tint.opacity(0.16), in: Circle())
                .accessibilityHidden(true)
                .padding(.bottom, LK.Spacing.xs)
            Text(host.instanceName)
                .font(LK.Typography.largeTitle)
                .dynamicTypeSize(...DynamicTypeSize.accessibility3)  // words stay whole
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            InstanceStateLine(state: gateway.state, text: isWorking ? "Reconnecting…" : "Not connected")
                .dynamicTypeSize(...DynamicTypeSize.accessibility3)  // stays on one line
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 56)
        .padding(.bottom, LK.Spacing.sm)
    }

    /// What's wrong and what to do.
    private func troubleCard(_ trouble: ReconnectWords.Trouble) -> some View {
        VStack(alignment: .leading, spacing: LK.Spacing.md) {
            VStack(alignment: .leading, spacing: LK.Spacing.sm) {
                Text(trouble.title).font(LK.Typography.headline).accessibilityAddTraits(.isHeader)
                Text(trouble.words).font(LK.Typography.callout).textSelection(.enabled)
            }
            if trouble.networkMightHelp { LKTailscaleHelp(endpoints: host.endpoints) }
        }
        .lkSoftCard(padding: 16, tint: LK.Palette.warning)
    }
}

/// What the Reconnecting page says.
enum ReconnectWords {
    struct Trouble: Equatable {
        let title: String
        let words: String
        /// Another network (Tailscale) could be the answer; not when the instance itself refused.
        var networkMightHelp = true
    }

    static func looking(slow: Bool) -> String {
        slow ? "Still looking. On slow \(InstanceWords.wifi) this can take up to 15 seconds."
             : "Looking for it on every address this iPhone knows."
    }

    /// Why it isn't connected, and what to do; nil while it's trying.
    static func trouble(_ state: GatewayConnectionState, name: String) -> Trouble? {
        switch state {
        case .disconnected:
            return Trouble(title: "Lekora Isn't Connected", words: "You're still paired with \(name). Try again to reconnect.")
        case .error(let reason):
            if reason == RouteProberError.certificateMismatch.errorDescription {
                return Trouble(title: "Lekora Didn't Connect, to Be Safe",
                               words: "What answered isn't the \(name) this iPhone was paired with: its security certificate doesn't match. If you reinstalled Lekora there, forget this instance and pair again with a new code.",
                               networkMightHelp: false)
            }
            if reason == GatewayClient.connectionRefused {
                return Trouble(title: "It Didn't Accept This iPhone",
                               words: "If trying again doesn't help, forget this instance and pair again with a new code.",
                               networkMightHelp: false)
            }
            if reason.hasPrefix("Can't reach") {
                return Trouble(title: "Can't Reach It Right Now",
                               words: "Check that the machine Hermes runs on is on, and that this iPhone is on the same \(InstanceWords.wifi) or on Tailscale. You're still paired.")
            }
            return Trouble(title: "Couldn't Connect", words: reason)
        case .probing, .pairing, .connecting, .connected:
            return nil
        }
    }
}

/// When the instance can't be reached (docs/tailscale.md): whether Tailscale is the missing piece, with a
/// button to Tailscale (its app, or the App Store when it isn't installed).
struct LKTailscaleHelp: View {
    /// The addresses this phone knows for the instance.
    let endpoints: [String]
    @Environment(\.openURL) private var openURL
    @State private var onTailscale = LKRoute.phoneOnTailscale()

    private var instanceOnTailscale: Bool { endpoints.contains { LKRoute.of($0) == .tailscale } }

    var body: some View {
        Group {
            if instanceOnTailscale && !onTailscale {
                help("Away from home? This iPhone isn't on Tailscale right now. Turn it on, then try again.") {
                    LKPillButton("Turn On Tailscale", systemImage: "network") { Self.open(openURL) }
                }
            } else if !instanceOnTailscale {
                help("This instance can only be reached on its home network. To use Lekora anywhere, install Tailscale on the machine Hermes runs on and on this iPhone (same account); Lekora finds the new address by itself.") {
                    LKPillButton("Get Tailscale", systemImage: "arrow.down.app") { openURL(LKRoute.tailscaleAppStore) }
                }
            }
        }
        .onAppear { onTailscale = LKRoute.phoneOnTailscale() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            onTailscale = LKRoute.phoneOnTailscale()
        }
    }

    private func help<Action: View>(_ words: String, @ViewBuilder action: () -> Action) -> some View {
        VStack(alignment: .leading, spacing: LK.Spacing.xs) {
            Text(words)
                .font(LK.Typography.subheadline).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            action()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Tailscale's app, or its App Store page when it isn't installed.
    static func open(_ openURL: OpenURLAction) {
        openURL(LKRoute.tailscaleApp) { opened in
            if !opened { openURL(LKRoute.tailscaleAppStore) }
        }
    }
}
