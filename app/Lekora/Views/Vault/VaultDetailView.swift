import SwiftUI

/// One saved login (docs/vault.md): its website, user name and password (hidden until Show), who can use it,
/// Edit and Remove. A card or an address only has its name, who has it, and Remove.
struct VaultDetailView: View {
    @ObservedObject var gateway: GatewayClient
    @ObservedObject var model: VaultModel
    var said: (String) -> Void = { _ in }

    @State private var item: VaultItem
    @State private var removing = false
    @State private var working = false
    @State private var deleting = false
    @State private var fetching = false
    @State private var problem: String?
    @State private var toast: LKToast?
    @State private var copies = 0
    /// The found address whose buttons take taps: not one that only just appeared under your finger.
    @State private var armed: String?
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.dismiss) private var dismiss

    init(gateway: GatewayClient, model: VaultModel, item: VaultItem, said: @escaping (String) -> Void = { _ in }) {
        self.gateway = gateway
        self.model = model
        self.said = said
        _item = State(initialValue: item)
    }

    private var title: String { VaultList.title(item) }

    var body: some View {
        LKPage {
            if model.isUnlocked { page }
        }
        .navigationTitle(VaultList.kind(item.kind))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if item.isLogin, model.isUnlocked {
                ToolbarItem(placement: .primaryAction) {
                    Button("Edit") { model.draft = VaultDraft(changing: item) }
                        .disabled(!gateway.isOnline)
                }
            }
        }
        .sheet(isPresented: Binding(get: { model.isUnlocked && model.draft?.original != nil }, set: { _ in })) {
            VaultEditorView(gateway: gateway, model: model) { toast = LKToast(text: $0) }
        }
        .onChange(of: model.saved) { _, saved in
            if let saved, saved.replaced == item.id { item = saved.item }
        }
        // Read again: an agent or another phone may have changed it.
        .onChange(of: model.items) { if let now = model.current(of: item) { item = now } }
        .onChange(of: model.isUnlocked) { _, unlocked in if !unlocked { dismiss() } }
        .onDisappear { model.hide(item) }
        .sensoryFeedback(.success, trigger: copies)
        .lkToast($toast)
    }

    @ViewBuilder
    private var page: some View {
        McpTitle(tile: vaultTile(item, size: 60), title: VaultText.wrapping(title),
                 words: item.isLogin ? VaultText.wrapping(VaultList.detail(item)) : "") {
            if item.website?.hasPrefix("http://") == true {
                LKTag("Not encrypted", symbol: "lock.open.fill", tint: LK.Palette.warning)
            }
        }
        if let problem { LKNotice(.warning, problem) }
        signInPage
        if item.isLogin {
            login
        } else {
            LKSectionNote("Saved by Hermes. Lekora doesn't show what's in it.")
        }
        LKSectionTitle("Who Can Use It")
        LKRowsCard {
            ForEach(item.agents, id: \.self) { id in
                HStack(spacing: LK.Spacing.md) {
                    LKAgentAvatar(id: id, palette: gateway.avatarPalettes[id], size: 32)
                        .accessibilityHidden(true)
                    Text(gateway.agentName(id)).font(LK.Typography.body.weight(.medium))
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 52)
                .accessibilityElement(children: .combine)
            }
        }
        LKPillButton(deleting ? "Removing…" : "Remove", systemImage: "trash", tint: LK.Palette.danger) { removing = true }
            .disabled(working || !gateway.isOnline)
            .padding(.top, LK.Spacing.md)
            // On the button, so the question opens from it.
            .confirmationDialog(item.isLogin ? "Remove this login for \(title)?" : "Remove \(title)?",
                                isPresented: $removing, titleVisibility: .visible) {
                Button("Remove", role: .destructive) { remove() }
            } message: {
                Text(VaultText.removing(item, agents: item.agents.map(gateway.agentName)))
            }
    }

    @ViewBuilder
    private var signInPage: some View {
        switch VaultList.signInPage(item) {
        case .checking:
            HStack(spacing: LK.Spacing.sm) {
                ProgressView().controlSize(.small)
                Text(VaultText.checking).font(LK.Typography.footnote).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        case .found(let entered): LKSectionNote(VaultText.found(entered: entered))
        case .confirmed: LKSectionNote(VaultText.confirmed)
        case .notFound: LKSectionNote(VaultText.notFound)
        case .ask(let found): asking(found)
        case nil: EmptyView()
        }
    }

    /// Two addresses in full and two equal buttons: where the password gets typed is your choice.
    private func asking(_ found: String) -> some View {
        VStack(alignment: .leading, spacing: LK.Spacing.md) {
            Text(VaultText.ask)
                .font(LK.Typography.subheadline)
                .fixedSize(horizontal: false, vertical: true)
            address("Found", found)
            if let website = item.website { address("Yours", website) }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: LK.Spacing.md) { decisions }
                VStack(alignment: .leading, spacing: LK.Spacing.md) { decisions }
            }
            .disabled(working || !gateway.isOnline)
            .allowsHitTesting(armed == found)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .lkSoftCard(padding: LK.Spacing.lg)
        .task(id: found) {
            try? await Task.sleep(nanoseconds: 800_000_000)
            if !Task.isCancelled { armed = found }
        }
    }

    /// Never cut short: the end of an address is what says whose it is.
    private func address(_ whose: String, _ website: String) -> some View {
        let shown = VaultList.address(website)
        return VStack(alignment: .leading, spacing: 2) {
            Text(whose).font(LK.Typography.caption).foregroundStyle(.secondary)
            Text(VaultText.wrappingAnywhere(shown))
                .font(LK.Typography.body.weight(.semibold))
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(whose): \(shown)")
    }

    @ViewBuilder
    private var decisions: some View {
        LKPillButton("Use this address") { decide { try await model.useFoundAddress(of: item) } }
        LKPillButton("Keep mine") { decide { try await model.keepAddress(of: item) } }
    }

    private func decide(_ work: @escaping () async throws -> Void) {
        working = true
        problem = nil
        Task {
            defer { working = false }
            do {
                try await work()
            } catch is VaultModel.Locked {
            } catch {
                problem = OneAdd.replyLost(error)
                    ? "The connection dropped, so Lekora can't tell whether that was done. Go back and pull down to check."
                    : VaultText.problem(error)
                await model.load()
            }
        }
    }

    @ViewBuilder
    private var login: some View {
        let secret = model.revealed[item.id]
        LKRowsCard {
            if let website = item.website, !website.isEmpty {
                row("Website", VaultList.address(website)) {
                    LKPillButton("Copy", systemImage: "doc.on.doc") { copy(VaultList.ascii(website), "Website") }
                        .accessibilityLabel("Copy website")
                }
            }
            row("User Name", VaultList.detail(item)) {
                if let username = item.username, !username.isEmpty {
                    LKPillButton("Copy", systemImage: "doc.on.doc") { copy(username, "User name") }
                        .accessibilityLabel("Copy user name")
                }
            }
            passwordRow(secret)
        }
        if let secret, secret.differs, let first = item.refs.first {
            LKNotice(.info, VaultText.differs(gateway.agentName(first.profile_id)))
        }
        LKSectionNote(VaultText.neverSeen)
    }

    private func passwordRow(_ secret: VaultSecret?) -> some View {
        LKHeadRow {
            VStack(alignment: .leading, spacing: 2) {
                Text("Password").font(LK.Typography.caption).foregroundStyle(.secondary)
                if let secret {
                    // Not selectable: that would copy it without the minute's limit.
                    Text(VaultText.wrappingAnywhere(secret.password)).font(LK.Typography.body.monospaced())
                        .accessibilityLabel(secret.password)
                        .speechSpellsOutCharacters()
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("••••••••").font(LK.Typography.body).accessibilityLabel("Hidden")
                }
            }
            .accessibilityElement(children: .combine)
        } button: {
            HStack(spacing: LK.Spacing.sm) {
                if fetching { ProgressView().accessibilityLabel("Fetching the password") }
                LKPillButton(secret == nil ? "Show" : "Hide", systemImage: secret == nil ? "eye" : "eye.slash") {
                    if secret == nil { show() } else { model.hide(item) }
                }
                .accessibilityLabel(secret == nil ? "Show password" : "Hide password")
                LKPillButton("Copy", systemImage: "doc.on.doc") { copyPassword() }
                    .accessibilityLabel("Copy password")
            }
            .disabled(fetching || (!gateway.isOnline && secret == nil))
        }
        .padding(.vertical, 10)
    }

    private func row<Button: View>(_ name: String, _ value: String, @ViewBuilder button: @escaping () -> Button) -> some View {
        LKHeadRow {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(LK.Typography.caption).foregroundStyle(.secondary)
                Text(VaultText.wrapping(value)).font(LK.Typography.body).fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
        } button: {
            button()
        }
        .padding(.vertical, 10)
    }

    // MARK: - Doing it

    private func copy(_ text: String, _ what: String) {
        model.copy(text)
        copies += 1
        toast = LKToast(text: "\(what) copied. It clears in a minute.")
    }

    private func show() {
        fetch {
            try await model.show(item)
            if model.revealed[item.id] != nil { LKSpoken.now("Password shown") }
        }
    }

    private func copyPassword() {
        fetch {
            let secret = try await model.copyPassword(of: item)
            copies += 1
            let whose = secret.differs ? item.refs.first.map { " This is \(gateway.agentName($0.profile_id))'s." } ?? "" : ""
            toast = LKToast(text: "Password copied. It clears in a minute." + whose)
        }
    }

    private func fetch(_ work: @escaping () async throws -> Void) {
        fetching = true
        problem = nil
        Task {
            defer { fetching = false }
            do {
                try await work()
            } catch is VaultModel.Locked {
            } catch {
                problem = VaultText.problem(error)
                if VaultText.isGone(error) { await model.load() }
            }
        }
    }

    private func remove() {
        working = true
        deleting = true
        problem = nil
        Task {
            defer { working = false; deleting = false }
            do {
                try await model.remove(item)
                said("Removed")
                dismiss()
            } catch is VaultModel.Locked {
            } catch {
                problem = OneAdd.replyLost(error)
                    ? "The connection dropped, so Lekora can't tell whether it was removed. Go back and pull down to check."
                    : VaultText.problem(error)
                if VaultText.isGone(error) { await model.load() }
            }
        }
    }
}
