import SwiftUI

/// Hermes Instances (docs/multiple-instances.md): a card for each paired instance, saying whether it's connected
/// and through what, or why not, with Try Again; a page for each; and Add an Instance. Opened from the left menu.
struct ComputersView: View {
    @ObservedObject var hosts: HostsModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var adding = false

    var body: some View {
        let clients = InstanceWords.notConnectedFirst(hosts.clients.filter { $0.savedHost != nil }, state: \.state)
        NavigationStack {
            LKPage {
                if let notice = hosts.notice { noticeCard(notice) }
                // By instance: paired again, it's the same card and page with a new connection.
                ForEach(clients, id: \.savedHost?.instanceId) { client in
                    InstanceCard(hosts: hosts, gateway: client)
                }
                if clients.isEmpty {
                    LKEmpty("No Hermes Instances", "Add the one your agents run on.", symbol: "server.rack")
                }
                if clients.count > 1 {
                    LKSectionNote("Each connects on its own: if one is off, the others keep working.")
                }
            }
            .animation(LK.Motion.respecting(reduceMotion, LK.Motion.appear), value: clients.map { $0.savedHost?.instanceId })
            .lkBottomBar {
                LKPrimaryButton("Add an Instance", systemImage: "plus") { adding = true }
            }
            .navigationTitle("Hermes Instances")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .sheet(isPresented: $adding) {
                AddComputerView(hosts: hosts)
            }
        }
        .tint(LK.Palette.accent)
    }

    /// An instance that went away with something to say: forgotten here but not reached, or it doesn't know this
    /// phone any more. Stays until it's been read.
    private func noticeCard(_ notice: String) -> some View {
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            HStack(alignment: .firstTextBaseline, spacing: LK.Spacing.sm) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(LK.Palette.warning).accessibilityHidden(true)
                Text(LocalizedStringKey(notice)).font(LK.Typography.callout).textSelection(.enabled)
            }
            LKPillButton("OK") { hosts.notice = nil }
        }
        .lkSoftCard(padding: 16, tint: LK.Palette.warning)
    }
}

// MARK: - Words

/// What to say about an instance, for its card, its page and the left menu.
enum InstanceWords {
    enum Health: Equatable { case connected, connecting, down }

    /// With a hyphen that never ends a line: "Wi-" and "Fi" stay together.
    static let wifi = "Wi\u{2011}Fi"

    static func health(_ state: GatewayConnectionState) -> Health {
        switch state {
        case .connected: return .connected
        case .disconnected, .error: return .down
        case .probing, .pairing, .connecting: return .connecting
        }
    }

    @MainActor static func name(_ gateway: GatewayClient) -> String { gateway.savedHost?.instanceName ?? "Hermes" }

    static func short(_ state: GatewayConnectionState) -> String {
        switch health(state) {
        case .connected: return "Connected"
        case .connecting: return "Connecting…"
        case .down: return "Not connected"
        }
    }

    /// "Connected through Tailscale"; without the address in use, or not connected: `short`.
    static func line(_ state: GatewayConnectionState, via: String?) -> String {
        guard health(state) == .connected, let via else { return short(state) }
        if isThisDevice(via) { return "Connected on this device" }
        return "Connected through \(route(LKRoute.of(via)))"
    }

    /// An address that means the device Lekora runs on (Hermes on the same Mac as the simulator, say).
    static func isThisDevice(_ endpoint: String) -> Bool {
        guard let host = URL(string: endpoint)?.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]")) else { return false }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return host == "localhost" || host.hasSuffix(".localhost") || host == "::1"
            || (parts.count == 4 && parts[0] == "127" && parts.allSatisfy { UInt8($0) != nil })
    }

    /// What an address is, on the instance's page.
    static func address(_ endpoint: String) -> (title: String, symbol: String) {
        if isThisDevice(endpoint) { return ("This device", "iphone") }
        let route = LKRoute.of(endpoint)
        switch route {
        case .home: return (route.label, "wifi")
        case .tailscale: return (route.label, "network")
        case .internet: return (route.label, "globe")
        }
    }

    static func route(_ route: LKRoute) -> String {
        switch route {
        case .home: return "home \(wifi)"
        case .tailscale: return "Tailscale"
        case .internet: return "the internet"
        }
    }

    /// Why it isn't connected, and what to do.
    static func why(_ state: GatewayConnectionState) -> String? {
        switch state {
        case .error(let reason):
            if reason == GatewayClient.connectionRefused {
                return "It didn't accept this iPhone. If trying again doesn't help, add it again with a new pairing code."
            }
            return reason
        case .disconnected: return "Lekora isn't connected to it right now. It keeps trying by itself."
        default: return nil
        }
    }

    /// "3 agents"; nothing while none are known.
    static func agents(_ count: Int) -> String? {
        count == 0 ? nil : count == 1 ? "1 agent" : "\(count) agents"
    }

    static func files(_ usage: FilesUsage) -> String {
        usage.count == 0 ? "None yet" : "\(LKFileText.size(usage.bytes)) · \(usage.count == 1 ? "1 file" : "\(usage.count) files")"
    }

    /// What the left menu says under Hermes Instances: nothing while all is well.
    static func down(_ states: [GatewayConnectionState]) -> String? {
        let down = states.filter { health($0) == .down }.count
        if down == 0 { return nil }
        return states.count == 1 ? "Not connected" : "\(down) not connected"
    }

    /// The ones to look at first; otherwise as they were paired. One that's trying again keeps its place.
    static func notConnectedFirst<Item>(_ items: [Item], state: (Item) -> GatewayConnectionState) -> [Item] {
        items.filter { health(state($0)) != .connected } + items.filter { health(state($0)) == .connected }
    }
}

/// A dot in the state's colour, and the words.
struct InstanceStateLine: View {
    let state: GatewayConnectionState
    let text: String
    @ScaledMetric(relativeTo: .subheadline) private var dot: CGFloat = 8

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Circle().fill(InstanceStateLine.tint(state)).frame(width: dot, height: dot)
                // Halfway up the letters.
                .alignmentGuide(.firstTextBaseline) { $0.height / 2 + dot * 0.66 }
                .accessibilityHidden(true)
            Text(text).multilineTextAlignment(.leading)
        }
        .font(LK.Typography.subheadline)
        .foregroundStyle(.secondary)
    }

    static func tint(_ state: GatewayConnectionState) -> Color {
        switch InstanceWords.health(state) {
        case .connected: return LK.Palette.success
        case .connecting: return KanbanBoard.slate
        case .down: return LK.Palette.warning
        }
    }
}

/// The instance's symbol in its state's colour.
private struct InstanceSymbol: View {
    let state: GatewayConnectionState
    var size: CGFloat = 44

    var body: some View {
        let down = InstanceWords.health(state) == .down
        Image(systemName: down ? "wifi.slash" : "server.rack")
            .font(size > 50 ? .title2.weight(.semibold) : .headline)
            .foregroundStyle(down ? LK.Palette.warning : LK.Palette.accent)
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // stays inside its circle
            .frame(width: size, height: size)
            .background((down ? LK.Palette.warning : LK.Palette.accent).opacity(0.16), in: Circle())
            .accessibilityHidden(true)
    }
}

// MARK: - The card

/// An instance: its name, how it's connected or why it isn't. Tap it for its page.
private struct InstanceCard: View {
    @ObservedObject var hosts: HostsModel
    @ObservedObject var gateway: GatewayClient

    var body: some View {
        let state = hosts.shownState(of: gateway)
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            NavigationLink {
                InstancePage(hosts: hosts, gateway: gateway, instanceId: gateway.savedHost?.instanceId ?? "")
            } label: {
                HStack(spacing: LK.Spacing.md) {
                    InstanceSymbol(state: state)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(InstanceWords.name(gateway)).font(LK.Typography.headline).foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)
                        InstanceStateLine(state: state, text: InstanceWords.line(state, via: gateway.connectedVia))
                        if let agents = InstanceWords.agents(gateway.enabledProfiles.count) {
                            Text(agents).font(LK.Typography.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)  // "Not connected" stays whole
                .contentShape(Rectangle())
            }
            .buttonStyle(.lkPressable)
            .accessibilityElement(children: .combine)
            if InstanceWords.health(state) != .connected {
                if let why = InstanceWords.why(state) {
                    Text(why).font(LK.Typography.subheadline).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                TryAgainButton(gateway: gateway)
            }
        }
        .lkSoftCard(padding: 16)
    }
}

private struct TryAgainButton: View {
    @ObservedObject var gateway: GatewayClient
    var filled = false

    var body: some View {
        let trying = InstanceWords.health(gateway.state) == .connecting
        LKPillButton(trying ? "Trying…" : "Try Again", systemImage: "arrow.clockwise", filled: filled) {
            Task { await gateway.resumeSavedSession() }
        }
        .disabled(trying)
        .accessibilityLabel(trying ? "Trying to connect to \(InstanceWords.name(gateway))" : "Try \(InstanceWords.name(gateway)) again")
        .accessibilityInputLabels([trying ? "Trying…" : "Try Again"])  // Voice Control: the words on it
    }
}

// MARK: - One instance

/// The page of an instance, on its connection of now: paired again meanwhile, the old one is shut down.
private struct InstancePage: View {
    @ObservedObject var hosts: HostsModel
    /// The connection it was opened with, for while it's being forgotten (the list has lost it by then).
    let gateway: GatewayClient
    let instanceId: String

    var body: some View {
        ComputerDetailView(hosts: hosts, gateway: hosts.client(for: instanceId) ?? gateway)
    }
}

/// One instance: how it's connected or why it isn't, its name, its files, its addresses, and Forget.
private struct ComputerDetailView: View {
    @ObservedObject var hosts: HostsModel
    @ObservedObject var gateway: GatewayClient
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var renaming = false
    @State private var newName = ""
    @State private var toast: LKToast?
    @State private var renamed = 0
    @State private var confirmingForget = false
    /// Its name while it's being forgotten (by then the phone has lost it).
    @State private var forgetting: String?
    /// Space this instance's files take (docs/files.md).
    @State private var usage: FilesUsage?
    @State private var askedUsage = false

    private var name: String { forgetting ?? InstanceWords.name(gateway) }
    private var isConnected: Bool { InstanceWords.health(gateway.state) == .connected }
    private var state: GatewayConnectionState { hosts.shownState(of: gateway) }

    var body: some View {
        LKPage {
            header
            // While a restart is under way, its own part below says where it stands.
            if !isConnected, gateway.restartingFrom == nil || gateway.restartOverdue { troubleCard }
            LKRowsCard {
                LKFactRow("Name", "pencil", value: name) {
                    newName = name
                    renaming = true
                }
                .disabled(!isConnected)
                .accessibilityHint("Renames it")
                filesRow
            }
            LKSectionNote((isConnected ? "The name is saved on the Hermes instance, so all your phones show it."
                                       : "Connect to this instance to rename it.")
                          + "\nFiles are the photos and files from your chats, kept on this instance like the chats themselves.")
            HermesRestartSection(gateway: gateway)
            addresses
            LKSecondaryButton("Forget This Instance…", systemImage: "trash", role: .destructive) { confirmingForget = true }
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)  // stays a button
                // On the button, so the question points at it.
                .confirmationDialog("Forget \(name)?", isPresented: $confirmingForget, titleVisibility: .visible) {
                    Button("Disconnect and Forget", role: .destructive) { forget() }
                } message: {
                    Text("This iPhone will disconnect from \(name) and be removed from its device list. To connect again you'll need a new pairing code from that Hermes instance. Your other instances stay connected." + gateway.forgetWarning)
                }
                .padding(.top, LK.Spacing.lg)
            LKSectionNote("Only this instance is removed from this iPhone; your others stay. Its chats stay on the instance.")
        }
        .task(id: isConnected) { await loadUsage() }
        .refreshable { await loadUsage() }
        .navigationTitle("Hermes Instance")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .alert("Rename Instance", isPresented: $renaming) {
            TextField("Name", text: $newName)
            Button("Save") { rename() }
            Button("Cancel", role: .cancel) {}
        }
        .sensoryFeedback(.success, trigger: renamed)
        .lkToast($toast)
        .overlay {
            if forgetting != nil { LKBlockingProgress("Forgetting \(name)…") }
        }
    }

    // MARK: Connected, or why not

    private var header: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: LK.Spacing.md))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 14))
        return layout {
            InstanceSymbol(state: state, size: 64)
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.title.weight(.bold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                InstanceStateLine(state: state, text: InstanceWords.line(state, via: gateway.connectedVia))
                if let agents = InstanceWords.agents(gateway.enabledProfiles.count) {
                    Text(agents).font(LK.Typography.subheadline).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, LK.Spacing.sm)
    }

    private var troubleCard: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.md) {
            Text(InstanceWords.why(state) ?? "Looking for it on every address this iPhone knows.")
                .font(LK.Typography.callout)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            TryAgainButton(gateway: gateway, filled: true)
            let endpoints = gateway.savedHost?.endpoints ?? []
            if !endpoints.allSatisfy(InstanceWords.isThisDevice) {
                LKTailscaleHelp(endpoints: endpoints).frame(maxWidth: .infinity)
            }
        }
        .lkSoftCard(padding: 16, tint: LK.Palette.warning)
    }

    // MARK: What it has

    private var filesRow: some View {
        InstanceFact(title: "Files", symbol: "photo.on.rectangle",
                     value: usage.map(InstanceWords.files) ?? (isConnected && !askedUsage ? "…" : "Unknown"))
    }

    @ViewBuilder
    private var addresses: some View {
        let endpoints = gateway.savedHost?.endpoints ?? []
        if !endpoints.isEmpty {
            LKSectionTitle("Addresses")
            LKRowsCard {
                ForEach(endpoints, id: \.self) { endpoint in
                    let address = InstanceWords.address(endpoint)
                    InstanceFact(title: address.title, symbol: address.symbol, value: URL(string: endpoint)?.host ?? endpoint,
                                 inUse: isConnected && endpoint == gateway.connectedVia, stacked: true)
                }
            }
            LKSectionNote("The phone tries them all at once and uses whichever answers first. They update by themselves each time it connects.")
        }
    }

    // MARK: Changes

    private func loadUsage() async {
        guard isConnected else { return }
        if let fresh = await gateway.filesUsage() { usage = fresh }
        askedUsage = true
    }

    private func rename() {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != name else { return }
        Task {
            do {
                try await gateway.renameInstance(trimmed)
                renamed += 1
                toast = LKToast(text: "Renamed")
            } catch {
                toast = LKToast(text: "Couldn't rename it: \(error.localizedDescription)")
            }
        }
    }

    private func forget() {
        guard forgetting == nil else { return }
        forgetting = name
        Task {
            // Couldn't be reached: the list says what to do, or the setup screen when it was the last one.
            if let message = await hosts.forget(gateway) { hosts.notice = message }
            dismiss()
        }
    }
}

/// Something about the instance to read, not to change.
private struct InstanceFact: View {
    let title: String
    let symbol: String
    let value: String
    var inUse = false
    /// The value under the title (an address, which is long).
    var stacked = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 24

    var body: some View {
        let under = stacked || typeSize.isAccessibilitySize
        HStack(spacing: LK.Spacing.md) {
            Image(systemName: symbol).foregroundStyle(LK.Palette.accent).frame(width: iconWidth).accessibilityHidden(true)
            if under {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(value).font(stacked ? LK.Typography.footnote : LK.Typography.body).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Spacer(minLength: 0)
            } else {
                Text(title)
                Spacer(minLength: LK.Spacing.sm)
                Text(value).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
            }
            if inUse {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(LK.Palette.success).accessibilityLabel("In use")
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)  // words stay whole
        .padding(.vertical, stacked ? 8 : 0)
        .frame(minHeight: 48)
        .accessibilityElement(children: .combine)
    }
}

/// Pairing another computer: the setup wizard, then choosing its agents.
struct AddComputerView: View {
    @ObservedObject var hosts: HostsModel
    /// The client doing this pairing (the model makes a new one for the next pairing).
    @StateObject private var client: GatewayClientBox
    @Environment(\.dismiss) private var dismiss

    init(hosts: HostsModel) {
        self.hosts = hosts
        _client = StateObject(wrappedValue: GatewayClientBox(hosts.pairing))
    }

    var body: some View {
        AddComputerSteps(gateway: client.gateway, done: { dismiss() })
    }
}

/// Keeps the same pairing client for the whole sheet.
final class GatewayClientBox: ObservableObject {
    let gateway: GatewayClient
    init(_ gateway: GatewayClient) { self.gateway = gateway }
}

private struct AddComputerSteps: View {
    @ObservedObject var gateway: GatewayClient
    let done: () -> Void

    var body: some View {
        Group {
            if gateway.isSettingUp {
                SetupPagesView(gateway: gateway, adding: true)
            } else if case .connected = gateway.state {
                if gateway.needsProfileChoice {
                    ChooseProfilesView(gateway: gateway, mode: .setup)
                } else {
                    Color.clear.onAppear(perform: done)
                }
            } else {
                SetupWizardView(gateway: gateway, addingComputer: true)
            }
        }
    }
}
