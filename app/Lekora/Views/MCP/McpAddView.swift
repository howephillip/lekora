import SwiftUI

/// A server that can be added, wherever it comes from.
struct McpOffer {
    let title: String
    var description = ""
    /// catalog | registry | custom
    let source: String
    var needs: [McpNeed] = []
    /// Needs an account sign-in after adding.
    var signsIn = false
    /// A program on the Hermes instance, not an address.
    var runsProgram = false
    /// What exactly: the registry's name and version, an address or a command.
    var exactly: String?
    /// Its maker's page.
    var page: URL?
    /// Hermes can only add it on the instance itself, with this command.
    var onlyWith: String?
    /// The request, for the chosen agents and the values typed in.
    let request: (_ to: [String], _ values: [String: String]) -> McpAddRequest

    func missing(_ values: [String: String]) -> Bool {
        needs.contains { $0.required && ($0.default ?? "").isEmpty && (values[$0.name] ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
    }
}

/// Any keys it needs and which agents get it, then add; then sign in if it needs an account.
struct McpAddView: View {
    @ObservedObject var gateway: GatewayClient
    let offer: McpOffer
    /// Closes the whole Add sheet.
    let finish: () -> Void

    @State private var chosen: Set<String> = []
    @State private var values: [String: String] = [:]
    @State private var adding = false
    @State private var result: McpChangeResult?
    @State private var problem: String?
    @State private var signedIn = false
    @State private var copied = false

    private var outcome: McpOutcome? { result.map { McpOutcome($0, signedIn: signedIn) } }

    var body: some View {
        LKPage {
            if let result, let outcome {
                done(result, outcome)
            } else {
                form
            }
        }
        .lkBottomBar { bar }
        .navigationTitle(result == nil ? "Add" : "")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(adding || result != nil)
        .interactiveDismissDisabled(adding)
        .sensoryFeedback(.success, trigger: outcome) { _, now in now != nil && now != .failed }
        .onAppear {
            if chosen.isEmpty { chosen = Set(gateway.profiles.map(\.profile_id)) }
            for need in offer.needs where values[need.name] == nil { values[need.name] = need.default ?? "" }
        }
    }

    // MARK: - Before

    @ViewBuilder
    private var form: some View {
        McpTitle(tile: McpTile(name: offer.title, size: 60), title: offer.title, words: offer.description) {
            McpOrigin(source: offer.source)
        }
        if offer.source == "registry" { McpCaution.notVetted }
        if offer.runsProgram { McpCaution.runsProgram }
        if offer.exactly != nil || offer.page != nil {
            VStack(alignment: .leading, spacing: LK.Spacing.xs) {
                if let exactly = offer.exactly {
                    Text(exactly).font(LK.Typography.footnote.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if let page = offer.page {
                    Link(destination: page) {
                        Label("See who made it at \(page.host() ?? "its page")", systemImage: "arrow.up.right.square")
                            .font(LK.Typography.subheadline.weight(.semibold))
                            .multilineTextAlignment(.leading)
                            .frame(minHeight: 44)
                    }
                    .tint(LK.Palette.accent)
                }
            }
            .lkSoftCard()
        }
        if let command = offer.onlyWith {
            onlyThere(command)
        } else {
            if !offer.needs.isEmpty {
                LKSectionTitle("What It Needs")
                LKRowsCard {
                    ForEach(offer.needs, id: \.name) { need in
                        McpField(title: need.prompt + (need.required ? "" : " (optional)"), words: need.prompt == need.name ? nil : need.name,
                                 prompt: need.default ?? (need.secret ? "Paste it here" : "Type it here"), secret: need.secret,
                                 text: Binding(get: { values[need.name] ?? "" }, set: { values[need.name] = $0 }))
                    }
                }
                if offer.needs.contains(where: \.secret) {
                    LKSectionNote("Keys are saved by Hermes on your Hermes instance, never on this iPhone, and aren't shown again.")
                }
            }
            if offer.signsIn { LKNotice(.info, "After adding it, you sign in to your account once. Every agent you pick uses it.") }
            LKSectionTitle("Which Agents Get It?")
            LKAgentPicker(gateway: gateway, chosen: $chosen)
        }
    }

    private func onlyThere(_ command: String) -> some View {
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            Label("Set This One Up on Your Hermes Instance", systemImage: "terminal.fill").font(LK.Typography.headline)
            Text("It signs in with a client set up there. Run this on your Hermes instance; it shows here afterwards.")
                .font(LK.Typography.subheadline).foregroundStyle(.secondary)
            Text(command).font(LK.Typography.code).textSelection(.enabled)
            LKPillButton(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                UIPasteboard.general.string = command
                copied = true
            }
        }
        .lkSoftCard(padding: 16)
    }

    // MARK: - After

    @ViewBuilder
    private func done(_ result: McpChangeResult, _ outcome: McpOutcome) -> some View {
        let look = look(outcome, result)
        LKEmpty(look.title, look.words, symbol: look.symbol, tint: look.tint)
        if !result.added.isEmpty || !result.failed.isEmpty {
            LKRowsCard {
                ForEach(result.added, id: \.self) { id in
                    LKAgentAccessRow(gateway: gateway, id: id, words: outcome == .signIn ? "Added, waiting for you to sign in" : "Has it now") {
                        Image(systemName: "checkmark.circle.fill").font(.title3)
                            .foregroundStyle(outcome == .signIn ? AnyShapeStyle(.tertiary) : AnyShapeStyle(LK.Palette.success))
                            .accessibilityHidden(true)
                    }
                }
                ForEach(result.failed, id: \.profile_id) { failed in
                    LKAgentAccessRow(gateway: gateway, id: failed.profile_id, words: failed.reason, wordsTint: LK.Palette.warning, faded: true) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(LK.Palette.warning).accessibilityHidden(true)
                    }
                }
            }
        }
        if let test = result.test, outcome == .noAnswer || test.ok && test.tools?.isEmpty == false {
            McpTestReport(test: test).lkSoftCard(padding: 16)
        }
        if outcome != .failed { LKSectionNote("Open chats get its tools on their next message.") }
    }

    private func look(_ outcome: McpOutcome, _ result: McpChangeResult) -> (title: String, words: String, symbol: String, tint: Color) {
        switch outcome {
        case .ready(let tools):
            return ("\(offer.title) Is Ready", "Your agents can use \(LKMcpText.tools(tools)) from it.", "checkmark.circle.fill", LK.Palette.success)
        case .signIn:
            return ("One More Step", "\(offer.title) needs you to sign in to your account. You sign in once; every agent you picked uses it.",
                    "person.badge.key.fill", LK.Palette.warning)
        case .signedIn:
            return ("Signed In", "Your agents can use \(offer.title) now.", "checkmark.seal.fill", LK.Palette.success)
        case .noAnswer:
            return ("Added, but Not Working Yet", "Check its settings, then tap Test Connection on its page.", "exclamationmark.triangle.fill", LK.Palette.warning)
        case .added:
            return ("Added", "Your agents can use \(offer.title) within a minute.", "checkmark.circle.fill", LK.Palette.success)
        case .alreadyThere:
            return ("Already There", "Every agent you picked has it already.", "checkmark.circle.fill", LK.Palette.accent)
        case .failed:
            return ("Couldn't Add It", "Nothing was changed for these agents.", "exclamationmark.triangle.fill", LK.Palette.warning)
        }
    }

    // MARK: - The main button

    @ViewBuilder
    private var bar: some View {
        if let problem { LKNotice(.warning, problem) }
        if let result, let outcome {
            if outcome == .signIn, let first = result.added.first {
                McpSignInButton(gateway: gateway, name: result.name, profileId: first, shareWith: Array(result.added.dropFirst()),
                                title: "Sign In to \(offer.title)", wide: true) { signIn in
                    if signIn.status == "approved" {
                        signedIn = true
                        problem = nil
                    } else {
                        problem = (signIn.error ?? "The sign-in didn't finish.") + " You can also sign in later, from the server's page."
                    }
                }
                LKSecondaryButton("Later", action: finish)
            } else if outcome == .failed {
                LKPrimaryButton("Change and Try Again") { self.result = nil }
                LKSecondaryButton("Close", action: finish)
            } else {
                LKPrimaryButton("Done", action: finish)
            }
        } else if offer.onlyWith != nil {
            LKPrimaryButton("Done", action: finish)
        } else {
            LKPrimaryButton(adding ? "Adding and Testing…" : chosen.isEmpty ? "Choose an Agent" : chosen.count == 1 ? "Add for 1 Agent" : "Add for \(chosen.count) Agents") {
                add()
            }
            .disabled(adding || chosen.isEmpty || offer.missing(values))
            if offer.missing(values) {
                Text("Fill in what it needs first.").font(LK.Typography.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func add() {
        adding = true
        problem = nil
        let to = gateway.profiles.map(\.profile_id).filter { chosen.contains($0) }
        let given = values.filter { !$0.value.isEmpty }
        Task {
            defer { adding = false }
            do {
                result = try await gateway.addMcpServer(offer.request(to, given))
            } catch {
                problem = LKMcpText.problem(error)
            }
        }
    }
}
