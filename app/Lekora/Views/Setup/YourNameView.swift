import SwiftUI

/// "Your Name" (docs/your-name.md): what your agents call you. Kept on each Hermes instance,
/// so it survives re-setup and a new phone; saved on every connected instance at once.
struct YourNameView: View {
    @ObservedObject var hosts: HostsModel
    @Environment(\.dismiss) private var dismiss
    /// What's been typed; until then, the name the instances know (also when one connects a moment later).
    @State private var typed: String?
    @State private var saving = false
    @State private var failure: String?
    @FocusState private var focused: Bool

    /// Instances that can keep the name (connected, with a plugin new enough).
    private var able: [GatewayClient] { hosts.clients.filter { $0.userName != nil && isConnected($0) } }
    private var known: String { hosts.clients.compactMap(\.userName).first { !$0.isEmpty } ?? "" }
    private var cleaned: String { YourNameWords.cleaned(typed ?? known) }

    private func isConnected(_ client: GatewayClient) -> Bool { InstanceWords.health(client.state) == .connected }

    private var left: String? {
        let others = hosts.clients.filter { client in !able.contains { $0 === client } }
        return YourNameWords.notSaved(offline: others.filter { !isConnected($0) }.map(InstanceWords.name),
                                      outdated: others.filter(isConnected).map(InstanceWords.name))
    }

    var body: some View {
        NavigationStack {
            LKPage {
                VStack(alignment: .leading, spacing: LK.Spacing.md) {
                    Text("What should your agents call you?")
                        .font(LK.Typography.title)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    TextField("Your name", text: Binding(get: { typed ?? known }, set: { typed = $0 }))
                        .font(.title3)
                        .textContentType(.givenName)
                        .submitLabel(.done)
                        .focused($focused)
                        .onSubmit { focused = false }
                        .accessibilityLabel("Your name")
                        .padding(.horizontal, 14)
                        .frame(minHeight: 52)
                        .background(LK.Canvas.page, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .contentShape(Rectangle())
                        .onTapGesture { focused = true }
                    Text("They see this name as the person they're talking to, instead of “Lekora”. Leave it empty if you'd rather not say.")
                        .font(LK.Typography.subheadline).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .lkSoftCard(padding: 16)
                if let failure { LKNotice(.warning, failure) }
                if let left { LKNotice(.warning, left) }
            }
            .navigationTitle("Your Name")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(saving || able.isEmpty)
                }
            }
        }
        .tint(LK.Palette.accent)
    }

    private func save() {
        let name = cleaned
        saving = true
        failure = nil
        Task {
            defer { saving = false }
            do {
                for client in able where client.userName != name {
                    try await client.setUserName(name)
                }
                dismiss()
            } catch {
                failure = "Couldn't save your name: \(error.localizedDescription)"
            }
        }
    }
}

enum YourNameWords {
    /// One space between words, none around them.
    static func cleaned(_ name: String) -> String { name.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    /// Which instances won't get the name now, and why.
    static func notSaved(offline: [String], outdated: [String]) -> String? {
        var parts: [String] = []
        if !offline.isEmpty {
            parts.append("Not saved on \(offline.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))) right now: \(offline.count == 1 ? "it isn't" : "they aren't") connected.")
        }
        if !outdated.isEmpty {
            parts.append("Not saved on \(outdated.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))): \(outdated.count == 1 ? "its Lekora plugin needs" : "their Lekora plugins need") updating.")
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }
}
