import SwiftUI

/// A new private job: what, when, and which chat it reports into (that chat's agent does it).
struct PrivateJobEditor: View {
    @ObservedObject var model: PrivateJobModel
    @ObservedObject var client: PrivateClient
    let host: PrivateHost
    let projectId: String
    let made: (PrivateJob) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var draft = PrivateJobDraft()
    @State private var saving = false
    @State private var problem: String?
    @FocusState private var writing: Bool

    private var chats: [PrivateChat] { client.jobChats(in: projectId) }
    private var changed: Bool { !draft.cleanPrompt.isEmpty || !draft.cleanName.isEmpty }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: LK.Spacing.lg) {
                    what
                    when
                    results
                }
                .padding(LK.Spacing.lg)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(LK.Canvas.page.ignoresSafeArea())
            .lkBottomBar {
                if let problem { LKNotice(.warning, problem) }
                LKPrimaryButton(saving ? "Making…" : draft.when == .now ? "Run Now" : "Make Job") { save() }
                    .disabled(!draft.isComplete || saving)
            }
            .navigationTitle("New Job")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { FormCancelButton(changed: changed) { dismiss() }.disabled(saving) }
            }
            .onAppear {
                if draft.chatId.isEmpty { draft.chatId = chats.first?.chat_id ?? "" }
                writing = true
            }
        }
        .interactiveDismissDisabled(saving || changed)
        .privateTyping()
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(LK.Typography.headline).padding(.leading, 4).accessibilityAddTraits(.isHeader)
    }

    private var what: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            heading("What Should It Do?")
            TextField("Look up… and tell me what changed", text: $draft.prompt, axis: .vertical)
                .lineLimit(3...10)
                .focused($writing)
                .onChange(of: draft.prompt) { _, new in
                    if new.count > PrivateJobDraft.maxPrompt { draft.prompt = String(new.prefix(PrivateJobDraft.maxPrompt)) }
                }
                .lkSoftCard()
            TextField("Name (optional)", text: $draft.name)
                .onChange(of: draft.name) { _, new in
                    if new.count > PrivateJobDraft.maxName { draft.name = String(new.prefix(PrivateJobDraft.maxName)) }
                }
                .lkSoftCard()
        }
    }

    private var when: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            heading("When")
            LKFlow(spacing: 8, lineSpacing: 2) {
                ForEach(PrivateJobDraft.When.allCases) { kind in
                    LKChip(symbol: kind.symbol, title: kind.rawValue, selected: draft.when == kind) {
                        writing = false
                        withAnimation(LK.Motion.respecting(reduceMotion, LK.Motion.snap)) { draft.when = kind }
                    }
                }
            }
            .sensoryFeedback(.selection, trigger: draft.when)
            if draft.when != .now { pickers }
        }
    }

    private var pickers: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.md) {
            switch draft.when {
            case .now:
                EmptyView()
            case .once:
                DatePicker("Day and time", selection: $draft.onceAt, in: Date.now...)
            case .daily, .weekdays:
                DatePicker("At", selection: $draft.time, displayedComponents: .hourAndMinute)
            case .every:
                Picker("Count in", selection: $draft.everyHours) {
                    Text("Hours").tag(true)
                    Text("Minutes").tag(false)
                }
                .pickerStyle(.segmented)
                .onChange(of: draft.everyHours) { _, hours in
                    if !hours { draft.everyCount = min(draft.everyCount, 59) }
                }
                Stepper(value: $draft.everyCount, in: 1...(draft.everyHours ? 168 : 59)) {
                    Text("Every \(PrivateWords.count(draft.everyCount, draft.everyHours ? "hour" : "minute"))")
                        .font(LK.Typography.headline)
                }
            case .words:
                TextField("every monday 8am", text: $draft.words)
                    .font(LK.Typography.headline)
                    .textInputAutocapitalization(.never)
                Text("For example: every 2h, every monday 9am, in 30m")
                    .font(LK.Typography.footnote).foregroundStyle(.secondary)
            }
        }
        .tint(LK.Palette.accent)
        .lkSoftCard(padding: 16)
    }

    private var results: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            heading("Results Go To")
            Menu {
                Picker("Chat", selection: $draft.chatId) {
                    ForEach(chats) { chat in
                        Text(host.name(chat.profile_id) + ": " + PrivateWords.title(chat)).tag(chat.chat_id)
                    }
                }
            } label: {
                HStack(spacing: LK.Spacing.md) {
                    if let chat = client.chat(draft.chatId) {
                        LKAgentAvatar(id: chat.profile_id, palette: host.palette(chat.profile_id), size: 32)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(PrivateWords.title(chat)).font(LK.Typography.body.weight(.semibold)).lineLimit(2)
                            Text("\(host.name(chat.profile_id)) does the job")
                                .font(LK.Typography.caption).foregroundStyle(.secondary)
                        }
                        .multilineTextAlignment(.leading)
                    } else {
                        Text("Choose a chat")
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(LK.Typography.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .foregroundStyle(.primary)
                .lkSoftCard()
            }
            .buttonStyle(.lkPressable)
            LKSectionNote("It knows the recent messages of that chat and the project’s goal and files. "
                          + PrivateJobWords.afterRestart)
        }
    }

    private func save() {
        guard !saving else { return }
        saving = true
        problem = nil
        writing = false
        Task {
            defer { saving = false }
            do {
                let job = try await model.create(draft)
                dismiss()
                made(job)
            } catch {
                if (error as? PrivateError)?.code == "TIMEOUT" {
                    // It may have been made: a second one would run too.
                    try? await model.load()
                    problem = "Your Hermes instance didn’t answer in time. Check the list before making it again."
                } else {
                    problem = PrivateJobWords.problem(error)
                }
            }
        }
    }
}

extension PrivateClient {
    /// The chats a new job can report into: not those whose agent is gone, which nobody can work in.
    func jobChats(in projectId: String) -> [PrivateChat] {
        chats(in: projectId).filter { !agentDeleted($0.chat_id) }
    }
}
