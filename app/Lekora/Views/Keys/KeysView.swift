import SwiftUI

/// Keys (docs/keys.md): the API keys your agents use, kept by Hermes and locked like the Vault. A list by what
/// they're for; a saved key is never shown, only its last 4 characters.
struct KeysView: View {
    @ObservedObject var gateway: GatewayClient
    @StateObject private var model: KeysModel

    @State private var query = ""
    @State private var opened: HermesKey?
    @State private var toast: LKToast?

    init(gateway: GatewayClient, model: @autoclosure @escaping () -> KeysModel? = nil) {
        self.gateway = gateway
        _model = StateObject(wrappedValue: model() ?? KeysModel(gateway: gateway))
    }

    var body: some View {
        content
            .background(LK.Canvas.page.ignoresSafeArea())
            .navigationTitle("Keys")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { toolbar }
            .task { await model.askFirstTime() }
            .task(id: [gateway.isOnline, model.isUnlocked]) { await model.load() }
            .navigationDestination(item: $opened) { key in
                KeyDetailView(gateway: gateway, model: model, key: key) { toast = LKToast(text: $0) }
            }
            // A key of your own, or one whose page the lock closed.
            .sheet(isPresented: Binding(get: { model.isUnlocked && model.draft != nil && opened == nil }, set: { _ in })) {
                KeyEditorView(gateway: gateway, model: model) { toast = LKToast(text: $0) }
            }
            .onChange(of: model.isUnlocked) { _, unlocked in
                guard !unlocked else { return }
                opened = nil
                query = ""
                toast = nil
                LKKeyboard.dismiss()
            }
            .sensoryFeedback(.success, trigger: model.isUnlocked) { _, unlocked in unlocked }
            .lkToast($toast)
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if model.isUnlocked, model.keys != nil {
            ToolbarItem(placement: .primaryAction) {
                Button { addOwn() } label: { Label("Add Your Own", systemImage: "plus") }
                    .disabled(!gateway.isOnline)
            }
        }
    }

    // MARK: - The page

    @ViewBuilder
    private var content: some View {
        if !model.isUnlocked {
            locked
        } else if let keys = model.keys {
            list(keys)
        } else {
            LKPage {
                if !gateway.isOnline {
                    LKEmpty.notConnected("Your keys are", gateway.savedHost?.instanceName)
                } else if let failure = model.failure {
                    LKEmpty.failed("Couldn't Read Your Keys", failure) { Task { await model.load() } }
                } else {
                    LKLoading()
                }
            }
        }
    }

    private var locked: some View {
        LKPage {
            LKEmpty("Keys Locked", KeysText.locked, symbol: "lock.fill", button: "Unlock") { Task { await model.unlock() } }
                .disabled(model.isAsking)
                .padding(.top, LK.Spacing.xxl)
            if let problem = model.lockProblem { LKNotice(.warning, problem) }
        }
    }

    private func list(_ keys: [HermesKey]) -> some View {
        let groups = KeysList.grouped(keys, query: query, agents: model.agents)
        return VStack(spacing: 0) {
            LKSearchField("Search keys", text: $query)
                .padding(.horizontal, LK.Spacing.lg)
                .padding(.bottom, LK.Spacing.sm)
            LKPage {
                notices
                if groups.isEmpty, !query.isEmpty {
                    LKEmpty("Nothing Found", "No key matches “\(query)”.", symbol: "magnifyingglass")
                }
                ForEach(groups) { group in
                    LKSectionTitle(group.title)
                    LKRowsCard {
                        ForEach(group.keys) { row($0) }
                    }
                }
                if query.isEmpty {
                    LKPillButton("Add Your Own", systemImage: "plus") { addOwn() }
                        .disabled(!gateway.isOnline)
                        .frame(maxWidth: .infinity)
                        .padding(.top, LK.Spacing.xs)
                    LKSectionNote(KeysText.neverShown)
                }
            }
            .refreshable { if let problem = await model.load() { toast = LKToast(text: "Couldn't refresh. \(problem)") } }
        }
    }

    /// What's still to do after a change, and what couldn't be read.
    @ViewBuilder
    private var notices: some View {
        if !model.unreadable.isEmpty {
            LKNotice(.warning, KeysText.unreadable(model.unreadable.map(gateway.agentName)))
        }
        let waiting = model.reports.values.filter { !$0.restart.isEmpty }
        if !waiting.isEmpty {
            let ids = Set(waiting.flatMap(\.restart))
            LKNotice(.warning, KeysText.restart(waiting.map(\.label).sorted(),
                                                model.agents.filter(ids.contains).map(gateway.agentName)))
        }
        ForEach(model.reports.keys.sorted(), id: \.self) { name in
            if let report = model.reports[name] {
                ForEach(report.failed, id: \.profile_id) { failure in
                    LKNotice(.warning, KeysText.failed(report.label, gateway.agentName(failure.profile_id), failure.reason))
                }
            }
        }
    }

    private func row(_ key: HermesKey) -> some View {
        // With one agent, its own words ("From your password manager").
        let only = model.agents.count == 1 ? model.agents.first : nil
        let who = KeysText.who(key, agent: only, agents: model.agents, name: gateway.agentName)
        let mark = KeysList.mark(key, among: model.agents)
        return Button {
            LKKeyboard.dismiss()
            opened = key
        } label: {
            LKHeadRow {
                VStack(alignment: .leading, spacing: 2) {
                    Text(KeysText.shown(key.label)).font(LK.Typography.headline).foregroundStyle(.primary)
                        .accessibilityLabel(key.label)
                    Text(who).font(LK.Typography.caption).foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            } button: {
                KeyMark(mark: mark)
            }
            .padding(.vertical, 10)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.lkPressable)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    private func addOwn() {
        LKKeyboard.dismiss()
        model.draft = KeyDraft(agents: Set(model.agents))
    }
}

/// The end of a row: the last characters, "Different keys", or Add.
private struct KeyMark: View {
    let mark: KeysList.Mark

    var body: some View {
        switch mark {
        case .add:
            Text("Add")
                .font(LK.Typography.captionStrong)
                .foregroundStyle(LK.Palette.accent)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(LK.Palette.accent.opacity(0.14), in: Capsule())
        case .different:
            Text("Different keys").font(LK.Typography.caption).foregroundStyle(.secondary)
        case .last4(let last):
            dots(KeysList.dots(last)).accessibilityLabel("Ends in \(last)")
        case .hidden:
            dots(KeysList.dots(nil)).accessibilityLabel("Set")
        }
    }

    private func dots(_ text: String) -> some View {
        Text(text).font(LK.Typography.subheadline.monospaced()).foregroundStyle(.secondary)
    }
}
