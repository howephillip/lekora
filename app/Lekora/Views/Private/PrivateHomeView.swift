import SwiftUI

// "Private, unlocked" (docs/designs/next/private-projects.png, 10): the private projects, listed as on the Projects
// page, then their chats, Change Private PIN and Lock.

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
        ZStack(alignment: .bottomTrailing) {
            LKPage(spacing: LK.Spacing.md, bottom: 96) {
                if !client.loaded {
                    if let failure {
                        LKEmpty.failed("Couldn’t Load Private", failure) { Task { await load() } }
                    } else {
                        LKLoading()
                    }
                } else if client.projects.isEmpty {
                    LKEmpty("No Projects Yet", "A private project keeps its chats, jobs and files behind your private PIN.",
                            symbol: "lock", button: "New Project") { making = true }
                } else {
                    ForEach(client.projects) { project in
                        Button { path.append(.project(project.project_id)) } label: { PrivateProjectCard(project: project) }
                            .buttonStyle(.lkPressable)
                    }
                    // Home leaves private chats out, so they're listed here.
                    if !client.chats.isEmpty {
                        LKSectionTitle("Chats").accessibilityAddTraits(.isHeader)
                        PrivateChatList(client: client, host: host, chats: client.chats,
                                        open: { path.append(.chat($0)) }, failed: { toast = LKToast(text: $0) })
                    }
                }
            }
            .refreshable { await load() }
            if !client.projects.isEmpty {
                LKComposeButton("New Project", symbol: "plus") { making = true }
                    .padding(LK.Spacing.xl)
            }
        }
        .background(LK.Canvas.page.ignoresSafeArea())
        .lkBottomBar { pin }
        .lkToast($toast, above: 110)
        .navigationTitle("Private")
        .navigationSubtitle(host.computer ?? "")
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

/// A private project on the Private page: the Projects page's card, with a lock where the emoji is.
struct PrivateProjectCard: View {
    let project: PrivateProject

    private var line: String {
        PrivateWords.count(project.chats, "chat") + " · " + PrivateWords.count(project.files, "file")
    }

    var body: some View {
        ProjectCardFrame(name: project.name, line: line, wide: true, spoken: "\(project.name), \(line)") {
            Image(systemName: "lock.fill").foregroundStyle(LK.Palette.accent)
        }
    }
}
