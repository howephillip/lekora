import SwiftUI

// "Private, unlocked": the private projects, listed as on the Projects page, then what is working or waiting for
// you right now. Back locks; Change Private PIN is in the "…" menu.

struct PrivateHomeView: View {
    @ObservedObject var client: PrivateClient
    let host: PrivateHost
    @Binding var path: [PrivateRoute]
    /// Back: it locks.
    let leave: () -> Void

    @State private var changing = false
    @State private var making = false
    @State private var failure: String?
    @State private var toast: LKToast?
    /// The chats a job is running in.
    @State private var running: Set<String> = []
    /// Moves on, so a card that ran out stops saying it needs you.
    @State private var now = Date()

    private var hasJobs: Bool { client.capabilities.contains(PrivateJobModel.capability) }
    /// Chats whose project can't be read: listed by themselves, so they can still be reached.
    private var strays: [PrivateChat] { client.chats.filter { client.project($0.project_id) == nil } }
    /// What is working or waiting for you, what waits first.
    private var happening: [PrivateChat] {
        let busy = client.chats.filter {
            client.project($0.project_id) != nil
                && ($0.waiting(at: now) > 0 || $0.working || $0.calling || running.contains($0.chat_id))
        }
        return busy.filter { $0.waiting(at: now) > 0 } + busy.filter { $0.waiting(at: now) == 0 }
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            LKPage(bottom: 96) {
                if !client.loaded {
                    if let failure {
                        LKEmpty.failed("Couldn’t Load Private", failure) { Task { await load() } }
                    } else {
                        LKLoading()
                    }
                } else if client.projects.isEmpty && client.chats.isEmpty {
                    LKEmpty("No Projects Yet", "A private project keeps its chats, jobs and files behind your private PIN.",
                            symbol: "folder", button: "New Project") { making = true }
                } else {
                    ForEach(client.projects) { project in
                        Button { path.append(.project(project.project_id)) } label: {
                            PrivateProjectCard(project: project, status: status(project))
                        }
                        .buttonStyle(.lkPressable)
                    }
                    if !happening.isEmpty {
                        LKSectionTitle("Now").accessibilityAddTraits(.isHeader)
                        chatList(happening)
                    }
                    if !strays.isEmpty {
                        LKSectionTitle("Other Chats").accessibilityAddTraits(.isHeader)
                        chatList(strays)
                    }
                }
            }
            .refreshable { await load() }
            if !client.projects.isEmpty || !client.chats.isEmpty {
                LKComposeButton("New Project", symbol: "plus") { making = true }
                    .padding(LK.Spacing.xl)
            }
        }
        .background(LK.Canvas.page.ignoresSafeArea())
        .lkToast($toast, above: 84)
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
                Menu {
                    Button("Change Private PIN", systemImage: "key") { changing = true }
                } label: {
                    Label("More", systemImage: "ellipsis")
                }
            }
        }
        .task {
            if !client.loaded { await load() }
        }
        // Read once; the instance says what changes after that.
        .task(id: hasJobs) {
            if hasJobs { try? await client.jobs.load() }
        }
        .onReceive(client.jobs.$jobs) { jobs in running = Set(jobs.filter(\.running).map(\.chat_id)) }
        .task {
            while !Task.isCancelled {
                now = Date()
                try? await Task.sleep(for: .seconds(30))
            }
        }
        .sheet(isPresented: $making) {
            PrivateNameSheet { name, goal, icon in
                do {
                    let project = try await client.createProject(name: name, goal: goal, icon: icon)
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

    private func status(_ project: PrivateProject) -> PrivateProjectStatus {
        PrivateProjectStatus(project, chats: client.chats(in: project.project_id), jobs: running, name: host.name,
                             now: now)
    }

    private func chatList(_ chats: [PrivateChat]) -> some View {
        PrivateChatList(client: client, host: host, chats: chats,
                        open: { path.append(.chat($0)) }, failed: { toast = LKToast(text: $0) }, jobs: running,
                        project: { chat in client.project(chat.project_id).map { $0.icon + " " + $0.name } })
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

/// A private project on the Private page: the Projects page's card.
struct PrivateProjectCard: View {
    let project: PrivateProject
    let status: PrivateProjectStatus

    var body: some View {
        ProjectCardFrame(name: project.name, line: status.line, needsYou: status.needsYou, wide: true,
                         spoken: "\(project.name), \(status.line)") {
            Text(project.icon)
        }
    }
}
