import SwiftUI

/// The Vault (docs/vault.md): the logins your agents can sign in with, kept by Hermes and locked behind Face ID.
/// Laid out like Apple's Passwords: locked first, then one row per website and user name.
struct VaultView: View {
    @ObservedObject var gateway: GatewayClient
    @StateObject private var model: VaultModel

    @State private var query = ""
    @State private var opened: VaultItem?
    @State private var toast: LKToast?
    @Environment(\.dynamicTypeSize) private var typeSize

    init(gateway: GatewayClient, model: @autoclosure @escaping () -> VaultModel? = nil) {
        self.gateway = gateway
        _model = StateObject(wrappedValue: model() ?? VaultModel(gateway: gateway))
    }

    var body: some View {
        content
            .background(LK.Canvas.page.ignoresSafeArea())
            .navigationTitle("Vault")
            .navigationSubtitle(gateway.savedHost?.instanceName ?? "")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .task { await model.askFirstTime() }
            .task(id: [gateway.isOnline, model.isUnlocked]) { await model.load() }
            .navigationDestination(item: $opened) { item in
                VaultDetailView(gateway: gateway, model: model, item: item) { toast = LKToast(text: $0) }
            }
            // A new login, or a change to one whose page the lock closed.
            .sheet(isPresented: Binding(get: { model.isUnlocked && model.draft != nil && opened == nil }, set: { _ in })) {
                VaultEditorView(gateway: gateway, model: model) { toast = LKToast(text: $0) }
            }
            .onChange(of: model.isUnlocked) { _, unlocked in
                guard !unlocked else { return }
                opened = nil
                query = ""
                toast = nil
                LKKeyboard.dismiss()
            }
            .sensoryFeedback(.success, trigger: model.isUnlocked) { _, unlocked in unlocked }
            .lkToast($toast, above: 100)
    }

    @ViewBuilder
    private var content: some View {
        if !model.isUnlocked {
            locked
        } else if let items = model.items {
            ZStack(alignment: .bottomTrailing) {
                list(items)
                if !items.isEmpty {
                    LKComposeButton("Add a Login", symbol: "plus") { add() }
                        .disabled(!gateway.isOnline)
                        .padding(LK.Spacing.xl)
                }
            }
        } else {
            LKPage {
                if !gateway.isOnline {
                    LKEmpty.notConnected("Your vault is", gateway.savedHost?.instanceName)
                } else if let failure = model.failure {
                    LKEmpty.failed("Couldn't Open the Vault", failure) { Task { await model.load() } }
                } else {
                    LKLoading()
                }
            }
        }
    }

    private var locked: some View {
        LKPage {
            LKEmpty("Vault Locked", "The logins your agents can sign in with. Unlock with Face ID or your iPhone passcode.",
                    symbol: "lock.fill", button: "Unlock") { Task { await model.unlock() } }
                .disabled(model.isAsking)
                .padding(.top, LK.Spacing.xxl)
            if let problem = model.lockProblem { LKNotice(.warning, problem) }
        }
    }

    private func list(_ items: [VaultItem]) -> some View {
        let logins = VaultList.logins(items, query: query, agentName: gateway.agentName)
        let others = VaultList.others(items, query: query, agentName: gateway.agentName)
        return VStack(spacing: 0) {
            if !items.isEmpty {
                LKSearchField("Search your vault", text: $query)
                    .padding(.horizontal, LK.Spacing.lg)
                    .padding(.bottom, LK.Spacing.sm)
            }
            LKPage(bottom: 96) {
                if !model.unreadable.isEmpty {
                    LKNotice(.warning, VaultText.unreadable(model.unreadable.map(gateway.agentName)))
                }
                if items.isEmpty {
                    LKEmpty("No Logins Yet", "Add a website, a user name and a password, and your agents can sign in there. They never see the password.",
                            symbol: "key.fill", button: "Add a Login") { add() }
                } else if logins.isEmpty && others.isEmpty {
                    LKEmpty("Nothing Found", "Nothing in your vault matches “\(query)”.", symbol: "magnifyingglass")
                }
                if !logins.isEmpty { rows(logins) }
                if !others.isEmpty {
                    LKSectionTitle("Cards and Addresses", count: others.count)
                    rows(others)
                }
            }
            .refreshable { if let problem = await model.load() { toast = LKToast(text: "Couldn't refresh. \(problem)") } }
        }
    }

    private func rows(_ items: [VaultItem]) -> some View {
        LKRowsCard {
            ForEach(items) { item in
                Button {
                    LKKeyboard.dismiss()
                    opened = item
                } label: {
                    McpHead(tile: vaultTile(item)) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(VaultText.wrapping(VaultList.title(item))).font(LK.Typography.headline).foregroundStyle(.primary)
                            Spacer(minLength: LK.Spacing.sm)
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                        Text(VaultText.wrapping(VaultList.detail(item))).font(LK.Typography.subheadline).foregroundStyle(.secondary)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                        LKAgentsLine(gateway: gateway, agents: item.agents.map { ($0, true) })
                        signInPage(item)
                    }
                    .multilineTextAlignment(.leading)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility3)  // an address stays readable
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.lkPressable)
            }
        }
    }

    /// Only what's going on or wants you; the rest is on the login's own page.
    @ViewBuilder
    private func signInPage(_ item: VaultItem) -> some View {
        switch VaultList.signInPage(item) {
        case .checking:
            HStack(spacing: LK.Spacing.xs) {
                ProgressView().controlSize(.mini)
                Text(VaultText.checking)
            }
            .font(LK.Typography.caption)
            .foregroundStyle(.secondary)
        case .ask:
            Label {
                Text(VaultText.askOnRow)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(LK.Palette.warning)
            }
            .font(LK.Typography.caption.weight(.semibold))
            .foregroundStyle(.primary)
        default:
            EmptyView()
        }
    }

    private func add() {
        LKKeyboard.dismiss()
        // Everyone at first, but an agent whose vault can't be read would make saving fail.
        model.draft = VaultDraft(agents: Set(gateway.profiles.map(\.profile_id)).subtracting(model.unreadable))
    }
}

/// A website's first letter, as on the MCP page; a card or an address has its own mark.
@MainActor
func vaultTile(_ item: VaultItem, size: CGFloat = 44) -> McpTile {
    McpTile(name: VaultList.title(item),
            symbol: item.isLogin ? nil : item.kind == "payment" ? "creditcard.fill" : item.kind == "address" ? "house.fill" : "key.fill",
            size: size)
}
