import SwiftUI

// "Private, unlocked" (docs/designs/next/private-projects.png, 10): the private projects, their chats, Change
// Private PIN and Lock.

struct PrivateHomeView: View {
    @ObservedObject var client: PrivateClient
    let host: PrivateHost
    @Binding var path: [PrivateRoute]
    /// Back and Lock: both lock.
    let leave: () -> Void

    @State private var changing = false
    @State private var making = false
    @State private var failure: String?
    @State private var toast: LKToast?

    var body: some View {
        LKPage(spacing: LK.Spacing.md) {
            Text("Private")
                .font(LK.Typography.largeTitle)
                .padding(.horizontal, LK.Spacing.xs)
                .accessibilityAddTraits(.isHeader)
            if !client.loaded {
                if let failure {
                    LKEmpty.failed("Couldn’t Load Private", failure) { Task { await load() } }
                } else {
                    LKLoading()
                }
            } else if client.projects.isEmpty {
                LKEmpty("Nothing Here Yet", "A private project keeps its chats and files behind your private PIN.",
                        symbol: "lock", button: "New Private Project") { making = true }
            } else {
                ForEach(client.projects) { project in
                    Button { path.append(.project(project.project_id)) } label: { PrivateProjectCard(project: project) }
                        .buttonStyle(.lkPressable)
                }
                if !client.chats.isEmpty {
                    Text("Chats")
                        .font(LK.Typography.captionStrong)
                        .textCase(.uppercase)
                        .foregroundStyle(LK.Palette.quietText)
                        .padding(.horizontal, LK.Spacing.xs)
                        .padding(.top, LK.Spacing.sm)
                        .accessibilityAddTraits(.isHeader)
                    PrivateChatList(client: client, host: host, chats: client.chats,
                                    open: { path.append(.chat($0)) }, failed: { toast = LKToast(text: $0) })
                }
            }
        }
        .refreshable { await load() }
        .lkBottomBar { pin }
        .lkToast($toast, above: 110)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(action: leave) { Image(systemName: "chevron.backward") }
                    .accessibilityLabel("Back")
                    .accessibilityHint("Locks Private")
            }
            ToolbarItem(placement: .primaryAction) {
                Button { making = true } label: { Image(systemName: "plus") }
                    .disabled(!client.loaded)
                    .accessibilityLabel("New Private Project")
            }
            #if os(iOS)
            ToolbarSpacer(.fixed, placement: .primaryAction)
            #endif
            ToolbarItem(placement: .primaryAction) {
                // Not a Label: in the bar it would shrink to its icon.
                Button(action: leave) {
                    HStack(spacing: 5) {
                        Image(systemName: "lock")
                        Text("Lock")
                    }
                    .font(LK.Typography.body.weight(.semibold))
                    .padding(.horizontal, LK.Spacing.xs)
                }
                .accessibilityLabel("Lock")
            }
        }
        .task {
            if !client.loaded { await load() }
        }
        .sheet(isPresented: $making) {
            PrivateNameSheet { name, goal in
                do {
                    let project = try await client.createProject(name: name, goal: goal)
                    path = [.project(project.project_id)]
                    return nil
                } catch {
                    return PrivateWords.reason(error)
                }
            }
        }
        #if os(iOS)
        .fullScreenCover(isPresented: $changing) { changePin }
        #else
        .sheet(isPresented: $changing) { changePin }
        #endif
    }

    private var changePin: some View {
        PrivatePinScreen(.change(
            check: { pin in await client.pinAnswer { try await client.unlock(pin) } },
            save: { old, new in await client.pinAnswer { try await client.changePin(from: old, to: new) } }),
            done: {
                changing = false
                toast = LKToast(text: "Private PIN changed")
            }, cancel: { changing = false })
    }

    private var pin: some View {
        VStack(spacing: LK.Spacing.sm) {
            Button { changing = true } label: {
                HStack {
                    Text("Change Private PIN").font(LK.Typography.body.weight(.semibold))
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(LK.Typography.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .lkSoftCard()
            }
            .buttonStyle(.lkPressable)
            Text("Locks by itself when you leave Lekora.")
                .font(LK.Typography.footnote)
                .foregroundStyle(LK.Palette.quietText)
                .multilineTextAlignment(.center)
        }
    }

    private func load() async {
        failure = nil
        do {
            try await client.refresh()
        } catch {
            if client.loaded {
                toast = LKToast(text: "Couldn’t refresh: \(PrivateWords.reason(error))")
            } else {
                failure = PrivateWords.reason(error)
            }
        }
    }
}

/// A private project on the Private page. It has no emoji, so a lock stands there.
struct PrivateProjectCard: View {
    let project: PrivateProject

    private var line: String {
        if !project.goal.isEmpty { return project.goal }
        return PrivateWords.count(project.chats, "chat") + " · " + PrivateWords.count(project.files, "file")
    }

    var body: some View {
        HStack(spacing: LK.Spacing.md) {
            Image(systemName: "lock.fill")
                .foregroundStyle(LK.Palette.accent)
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                .frame(width: 40, height: 40)
                .background(LK.Palette.accent.opacity(0.16), in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(project.name).font(LK.Typography.body.weight(.semibold)).lineLimit(2)
                Text(line).font(LK.Typography.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(LK.Typography.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .lkSoftCard()
        .accessibilityElement(children: .combine)
    }
}
