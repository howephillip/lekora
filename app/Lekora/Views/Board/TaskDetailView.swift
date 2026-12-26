import PhotosUI
import SwiftUI

/// One task (docs/kanban.md): what it is and how it's going, what to do next, what it needs from you, its
/// files, steps, comments and work so far. Every change goes to Hermes' board, whose rules decide.
struct TaskDetailView: View {
    @ObservedObject var gateway: GatewayClient
    let boardSlug: String
    let taskId: String
    /// The board it was opened from (its statuses and allowed moves); nil: loaded here.
    let board: KanbanBoardResult?

    @State private var ownBoard: KanbanBoardResult?
    @State private var detail: KanbanTaskResult?
    @State private var failure: String?
    @State private var problem: String?
    /// "It may have been added": the reply to a comment or a file was lost. Or the answer you sent again had
    /// arrived, and the task is waiting for something new.
    @State private var unsure: String?
    /// Something worth knowing after an action ("Split into 3 tasks").
    @State private var notice: String?
    /// What's going on now ("specify", "stop", …): its button is busy, the others wait.
    @State private var busy: String?
    @State private var changes = 0
    @State private var leaving = false

    @State private var comment = ""
    @State private var sending = false
    /// What's on its way, kept while it's unsure whether it arrived.
    @State private var words: TaskWords?
    @State private var continues = true
    @FocusState private var composing: Bool

    /// The task as it was when you opened its editor: a reload behind it, or its deletion, doesn't close it.
    @State private var editing: KanbanCard?
    @State private var assigning = false
    @State private var pickingDue = false
    @State private var pickingModel = false
    @State private var pickingWaits = false
    @State private var showingLog = false
    @State private var blocking = false
    /// A move that would stop an agent's work, until you've said yes.
    @State private var stopping: TaskStopping?
    @State private var reason = ""
    @State private var confirmingStop = false
    @State private var confirmingDelete = false

    @State private var photos: [PhotosPickerItem] = []
    @State private var choosingPhotos = false
    @State private var choosingFiles = false
    /// Files on their way up, by name.
    @State private var uploading: [LKPendingAttachment] = []
    @State private var sendingFiles = false
    /// Photos still being fetched (from iCloud, or long videos).
    @State private var fetching = 0
    /// The file being fetched to open (`FileToView.id`), and the ones the viewer shows.
    @State private var opening: String?
    @State private var opened: FilesToView?
    @State private var removing: KanbanFile?

    @State private var allRuns = false
    @State private var historyOpen = false

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 24

    private var known: KanbanBoardResult? { ownBoard ?? board }

    var body: some View {
        sheets(dialogs(page))
            .navigationTitle("Task")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if let task = detail?.task {
                    ToolbarItem(placement: .primaryAction) { actionsMenu(task) }
                }
            }
            .safeAreaInset(edge: .bottom) { composer }
            .sensoryFeedback(.success, trigger: changes)
            .fileViewer($opened)
            .letsGo(of: $opening, elsewhere: elsewhere)
            .modifier(TaskFilePicking(photos: $photos, choosingPhotos: $choosingPhotos, choosingFiles: $choosingFiles,
                                      fetching: $fetching, add: attach, failed: { problem = $0 }))
            // Again when the connection is back: what's shown may be old by then.
            .task(id: gateway.isOnline) { if gateway.isOnline || detail == nil { await load() } }
            .task(id: gateway.kanbanChanges) {
                guard detail != nil, let change = gateway.lastKanbanChange, change.board == boardSlug,
                      change.task_ids.contains(taskId) || change.task_ids.contains(where: linked.contains) else { return }
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
                await load()
            }
    }

    /// What else can be begun here: a file on its way doesn't open over it.
    private var elsewhere: [Bool] {
        let sheets = editing != nil || assigning || pickingDue || pickingModel || pickingWaits || showingLog
        let questions = blocking || stopping != nil || confirmingStop || confirmingDelete || removing != nil
        let notes = unsure != nil || problem != nil
        return [composing, choosingPhotos || choosingFiles, sheets, questions, notes]
    }

    private var linked: Set<String> {
        Set((detail?.parents ?? []).map(\.id) + (detail?.children ?? []).map(\.id))
    }

    // MARK: - The page

    @ViewBuilder
    private var page: some View {
        if let detail {
            ScrollView {
                VStack(alignment: .leading, spacing: LK.Spacing.md) {
                    header(detail.task)
                    nextSteps(detail.task)
                    if let notice { LKNotice(.info, notice).transition(.opacity) }
                    needsCard(detail.task)
                    troubleCard(detail)
                    factsCard(detail.task)
                    wordsCards(detail.task)
                    filesCard(detail)
                    stepsCard(detail)
                    childrenCard(detail)
                    commentsCard(detail)
                    workCard(detail)
                    historyCard(detail)
                }
                .padding(.horizontal, LK.Spacing.lg)
                .padding(.bottom, LK.Spacing.xl)
                .animation(LK.Motion.respecting(reduceMotion, LK.Motion.appear), value: detail)
            }
            .scrollDismissesKeyboard(.interactively)
            .refreshable { await load() }
            .background { wash(detail.task.status) }
        } else {
            LKPage {
                if !gateway.isOnline {
                    LKEmpty.notConnected("This task is", gateway.savedHost?.instanceName)
                } else if let failure {
                    LKEmpty.failed("Couldn't Load It", failure) { Task { await load() } }
                } else {
                    LKLoading()
                }
            }
        }
    }

    private func wash(_ status: String) -> some View {
        ZStack {
            LK.Canvas.page
            LinearGradient(colors: [KanbanBoard.tint(status).opacity(0.18), .clear],
                           startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.4))
        }
        .ignoresSafeArea()
    }

    private func header(_ task: KanbanCard) -> some View {
        let agent = TaskAgent(task.assignee, on: gateway)
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: LK.Spacing.md))
            : AnyLayout(HStackLayout(alignment: .top, spacing: LK.Spacing.lg))
        return layout {
            TaskAgentAvatar(agent: agent, size: 64, working: task.status == "running")
            VStack(alignment: .leading, spacing: 6) {
                Text(task.title)
                    .font(LK.Typography.title)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .accessibilityAddTraits(.isHeader)
                LKFlow(spacing: 8, lineSpacing: 6) {
                    TaskStatusPill(status: task.status, label: label(task.status))
                    Text(agent.name ?? "Nobody yet").font(LK.Typography.subheadline).foregroundStyle(.secondary)
                }
                if task.status == "running" {
                    HStack(spacing: LK.Spacing.sm) {
                        LKTypingDots()
                        if let since = task.running_since {
                            TimelineView(.periodic(from: .now, by: 30)) { context in
                                Text("Working for \(KanbanBoard.duration(context.date.timeIntervalSince1970 - since))")
                            }
                        } else {
                            Text("Working")
                        }
                    }
                    .font(LK.Typography.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityElement(children: .combine)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 4)
        .padding(.top, LK.Spacing.sm)
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(LK.Typography.headline).accessibilityAddTraits(.isHeader)
    }

    private func label(_ status: String) -> String { KanbanBoard.label(status, in: known) }

    private func allows(_ status: String, _ task: KanbanCard) -> Bool {
        known.map { KanbanBoard.moves(for: task, in: $0).contains(status) } ?? false
    }

    // MARK: - What's next

    @ViewBuilder
    private func nextSteps(_ task: KanbanCard) -> some View {
        let hasAgent = TaskAgent(task.assignee, on: gateway).known
        VStack(alignment: .leading, spacing: 4) {
            LKFlow(spacing: 8, lineSpacing: 2) {
                switch task.status {
                case "triage":
                    if !hasAgent {
                        LKPillButton("Choose Agent", systemImage: "person.fill", filled: true) { assigning = true }
                    } else if allows("ready", task) {
                        LKPillButton("Start", systemImage: "play.fill", filled: true) { move(to: "ready") }
                    }
                    LKPillButton(busy == "specify" ? "Writing…" : "Write It Up", systemImage: "text.badge.plus") { assist("specify") }
                    LKPillButton(busy == "decompose" ? "Splitting…" : "Split Into Tasks", systemImage: "arrow.triangle.branch") { assist("decompose") }
                case "todo", "scheduled":
                    if allows("ready", task) { LKPillButton("Start Now", systemImage: "play.fill", filled: true) { move(to: "ready") } }
                    if !hasAgent { LKPillButton("Choose Agent", systemImage: "person.fill") { assigning = true } }
                case "ready":
                    if !hasAgent { LKPillButton("Choose Agent", systemImage: "person.fill", filled: true) { assigning = true } }
                    if allows("done", task) { LKPillButton("Mark Done", systemImage: "checkmark") { move(to: "done") } }
                case "running":
                    LKPillButton(busy == "stop" ? "Stopping…" : "Stop", systemImage: "stop.fill", tint: LK.Palette.danger) { confirmingStop = true }
                case "blocked":
                    if allows("ready", task) { LKPillButton("Try Again", systemImage: "arrow.clockwise") { move(to: "ready") } }
                    if allows("done", task) { LKPillButton("Mark Done", systemImage: "checkmark") { move(to: "done") } }
                case "review":
                    if allows("done", task) { LKPillButton("Approve", systemImage: "checkmark", filled: true) { move(to: "done") } }
                    if allows("ready", task) {
                        LKPillButton("Send Back", systemImage: "arrowshape.turn.up.left") {
                            continues = true
                            composing = true
                        }
                    }
                case "done":
                    if allows("ready", task) { LKPillButton("Reopen", systemImage: "arrow.uturn.backward") { move(to: "ready") } }
                case KanbanBoard.archived:
                    if let back = ["todo", "triage", "ready"].first(where: { allows($0, task) }) {
                        LKPillButton("Restore", systemImage: "tray.and.arrow.up", filled: true) { move(to: back) }
                    }
                default:
                    EmptyView()
                }
            }
            .disabled(busy != nil)
            if task.status == "triage" {
                Text("Writing it up or splitting it uses a little AI.").font(LK.Typography.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 4)
    }

    @ViewBuilder
    private func needsCard(_ task: KanbanCard) -> some View {
        if task.status == "blocked" {
            VStack(alignment: .leading, spacing: LK.Spacing.sm) {
                Label("Needs Your Answer", systemImage: "hand.raised.fill")
                    .font(LK.Typography.headline)
                    .foregroundStyle(LK.Palette.warning)
                    .accessibilityAddTraits(.isHeader)
                if let needs = task.needs, !needs.isEmpty {
                    Text(LKMessageBubble.markdown(needs)).textSelection(.enabled)
                } else {
                    Text("It's waiting, without saying what for.").foregroundStyle(.secondary)
                }
                if !TaskAgent(task.assignee, on: gateway).known {
                    Divider()
                    Text("No agent here has this task, so nobody picks it up after you answer.")
                        .font(LK.Typography.subheadline).foregroundStyle(.secondary)
                    LKPillButton("Choose Agent", systemImage: "person.fill") { assigning = true }
                }
            }
            .lkSoftCard(padding: 16, tint: LK.Palette.warning)
        }
    }

    @ViewBuilder
    private func troubleCard(_ detail: KanbanTaskResult) -> some View {
        let warnings = detail.warnings ?? []
        let error = detail.task.last_error ?? ""
        let failures = detail.task.failures ?? 0
        let over = ["done", KanbanBoard.archived].contains(detail.task.status)
        if !warnings.isEmpty || (!over && (!error.isEmpty || failures > 0)) {
            VStack(alignment: .leading, spacing: LK.Spacing.md) {
                ForEach(Array(warnings.enumerated()), id: \.offset) { _, warning in
                    VStack(alignment: .leading, spacing: 3) {
                        Label(warning.title, systemImage: "exclamationmark.triangle.fill")
                            .font(LK.Typography.subheadline.weight(.semibold))
                            .foregroundStyle(warning.severity == "warning" ? LK.Palette.warning : LK.Palette.danger)
                        if let text = warning.detail, !text.isEmpty {
                            Text(text).font(LK.Typography.callout).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                }
                if !over, !error.isEmpty || failures > 0 {
                    VStack(alignment: .leading, spacing: 3) {
                        Label(failures > 1 ? "Failed \(failures) times" : "Last problem", systemImage: "xmark.octagon.fill")
                            .font(LK.Typography.subheadline.weight(.semibold))
                            .foregroundStyle(LK.Palette.danger)
                        if !error.isEmpty {
                            Text(error).font(LK.Typography.callout).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                }
            }
            .lkSoftCard(padding: 16)
        }
    }

    // MARK: - Facts

    private func factsCard(_ task: KanbanCard) -> some View {
        let agent = TaskAgent(task.assignee, on: gateway)
        let late = KanbanBoard.isOverdue(task)
        let fixed = task.status == KanbanBoard.archived
        return VStack(spacing: 0) {
            Group {
                LKFactRow("Agent", "person.fill", value: agent.name ?? "Nobody yet") { assigning = true }
                Divider()
                LKFactRow("Due", "calendar", value: task.due_at.map { dueWords($0) } ?? "No date",
                            tint: late ? LK.Palette.danger : nil) { pickingDue = true }
                Divider()
                LKMenuRow("Importance", "flag.fill", value: KanbanBoard.priorityName(task.priority)) {
                    ForEach(KanbanBoard.priorities, id: \.self) { value in
                        Button(KanbanBoard.priorityName(value)) { edit(KanbanEdit(priority: value)) }
                    }
                }
                Divider()
                LKFactRow("Model", "cpu", value: task.model.map(short) ?? "The agent's own") { pickingModel = true }
                Divider()
                LKMenuRow("Reasoning", "brain", words: ChatSettingsWords.reasoningNote, value: KanbanBoard.effortName(task.effort)) {
                    Button(KanbanBoard.effortName(nil)) { edit(KanbanEdit(effort: .some(nil))) }
                    ForEach(KanbanBoard.efforts, id: \.self) { level in
                        Button(KanbanBoard.effortName(level)) { edit(KanbanEdit(effort: .some(level))) }
                    }
                }
            }
            .disabled(fixed)
            quietFacts(task)
        }
        .lkSoftCard(padding: 14)
    }

    /// "Tomorrow", not "Due: Due tomorrow".
    private func dueWords(_ due: Double) -> String {
        let words = KanbanBoard.dueLabel(due)
        guard words.hasPrefix("Due ") else { return words }
        let rest = words.dropFirst(4)
        return rest.prefix(1).uppercased() + rest.dropFirst()
    }

    private func short(_ model: String) -> String { model.split(separator: "/").last.map(String.init) ?? model }

    @ViewBuilder
    private func quietFacts(_ task: KanbanCard) -> some View {
        let lines = [
            (task.skills ?? []).isEmpty ? nil : "Skills: \((task.skills ?? []).joined(separator: ", "))",
            task.goal == true ? "Keeps going until it's done" : nil,
            task.max_minutes.map { "Stops after \(KanbanBoard.duration(Double($0 * 60)))" },
            added(task),
        ].compactMap { $0 }
        if !lines.isEmpty {
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                ForEach(lines, id: \.self) { Text($0) }
            }
            .font(LK.Typography.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 10)
        }
    }

    private func added(_ task: KanbanCard) -> String? {
        let who = task.created_by.map { author($0) }
        guard let when = KanbanBoard.date(task.created_at) else { return who.map { "Added by \($0)" } }
        let ago = when.formatted(.relative(presentation: .named))
        return who.map { "Added \(ago) by \($0 == "You" ? "you" : $0)" } ?? "Added \(ago)"
    }

    // MARK: - Words

    @ViewBuilder
    private func wordsCards(_ task: KanbanCard) -> some View {
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            HStack {
                heading("Description")
                Spacer()
                Button { editing = task } label: {
                    Image(systemName: "pencil").font(.body.weight(.semibold)).foregroundStyle(LK.Palette.accent)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(known == nil)
                .accessibilityLabel("Edit Title and Description")
                .padding(.vertical, -7)
            }
            if let body = task.body, !body.isEmpty {
                TaskLongText(text: body)
            } else {
                Text("No details yet.").foregroundStyle(.secondary)
            }
        }
        .lkSoftCard(padding: 16)
        if let summary = task.summary, !summary.isEmpty {
            VStack(alignment: .leading, spacing: LK.Spacing.sm) {
                heading(task.status == "done" ? "What Came Out" : "Latest Update")
                TaskLongText(text: summary)
            }
            .lkSoftCard(padding: 16, tint: task.status == "done" ? LK.Palette.success : nil)
        }
        if let result = task.result, !result.isEmpty, result != task.summary {
            VStack(alignment: .leading, spacing: LK.Spacing.sm) {
                heading("Result")
                TaskLongText(text: result)
            }
            .lkSoftCard(padding: 16)
        }
    }

    // MARK: - Files

    private func filesCard(_ detail: KanbanTaskResult) -> some View {
        let files = detail.attachments ?? []
        return VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            heading(files.isEmpty ? "Files" : "Files · \(files.count)")
            ForEach(files) { file in
                let shown = FileToView(file, of: taskId, on: boardSlug)
                let who = file.author(assignee: detail.task.assignee, profiles: gateway.profiles, isMe: gateway.isMe)
                Button { open(file, among: files) } label: {
                    fileRow(shown, detail: shown.words(by: who), busy: opening == shown.id) { [gateway, taskId, boardSlug] _ in
                        await gateway.pictureFile(file, of: taskId, on: boardSlug)
                    }
                }
                .buttonStyle(.lkPressable)
                .accessibilityLabel(shown.spoken(by: who))
                .accessibilityValue(opening == shown.id ? "Opening" : "")
                .contextMenu {
                    Button("Open", systemImage: "eye") { open(file, among: files) }
                    Button("Remove…", systemImage: "trash", role: .destructive) { removing = file }
                }
                .accessibilityHint("Opens it")
                .accessibilityAction(named: "Remove") { removing = file }
            }
            ForEach(uploading) { file in
                fileRow(FileToView(id: file.id.uuidString, name: file.name, mime: file.mime, size: file.size),
                        detail: "Sending…", busy: true) { _ in nil }
            }
            if fetching > 0 { TaskFetchingRow(count: fetching) }
            if detail.task.status != KanbanBoard.archived {
                LKFlow(spacing: 8, lineSpacing: 2) {
                    LKPillButton("Add Photos", systemImage: "photo") { choosingPhotos = true }
                    LKPillButton("Add Files", systemImage: "paperclip") { choosingFiles = true }
                }
            }
        }
        .lkSoftCard(padding: 16)
    }

    private func fileRow(_ file: FileToView, detail: String, busy: Bool,
                         picture: @escaping @MainActor (FileToView) async -> URL?) -> some View {
        LKFileRowLayout(spacing: LK.Spacing.md) {
            FilePicture(file: file, instance: gateway.savedHost?.instanceId, busy: busy, ready: gateway.isOnline, load: picture)
            VStack(alignment: .leading, spacing: 1) {
                Text(file.name).font(LK.Typography.subheadline.weight(.semibold)).foregroundStyle(.primary)
                    .lineLimit(typeSize.isAccessibilitySize ? 4 : 2).truncationMode(.middle)
                Text(detail).font(LK.Typography.caption).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.leading)
        }
        .frame(minHeight: 48)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func open(_ file: KanbanFile, among files: [KanbanFile]) {
        FilesToView(files, first: file, of: taskId, on: boardSlug, from: gateway)
            .open(in: $opened, waiting: $opening, here: gateway.cachedTaskFile(file, of: taskId, on: boardSlug) != nil) {
                problem = plain($0)
            }
    }

    /// One after another: side by side, a file could show as sent and as sending at once.
    private func attach(_ file: LKPendingAttachment) {
        uploading.append(file)
        guard !sendingFiles else { return }
        sendingFiles = true
        Task {
            defer { sendingFiles = false }
            while let next = uploading.first {
                do {
                    try await gateway.attachToTask(taskId, on: boardSlug, next)
                    changes += 1
                    await load()
                } catch {
                    if OneAdd.replyLost(error) {
                        unsure = "The connection dropped while “\(next.name)” was on its way. Look under Files before you add it again."
                        await load()
                    } else {
                        problem = plain(error)
                    }
                }
                uploading.removeAll { $0.id == next.id }
            }
        }
    }

    // MARK: - Steps

    private func stepsCard(_ detail: KanbanTaskResult) -> some View {
        let done = detail.parents.filter { ["done", KanbanBoard.archived].contains($0.status) }.count
        return VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            LKHeadRow {
                heading("Waits On")
            } button: {
                if known != nil, detail.task.status != KanbanBoard.archived {
                    LKPillButton(detail.parents.isEmpty ? "Add" : "Change", systemImage: "link") { pickingWaits = true }
                }
            }
            if detail.parents.isEmpty {
                Text("Nothing. It can start as soon as it's ready.").font(LK.Typography.subheadline).foregroundStyle(.secondary)
            } else {
                ProgressView(value: Double(done), total: Double(detail.parents.count)) {
                    Text("\(done) of \(detail.parents.count) done").font(LK.Typography.subheadline).foregroundStyle(.secondary)
                }
                .tint(LK.Palette.success)
                ForEach(detail.parents) { linkedRow($0) }
            }
        }
        .lkSoftCard(padding: 16)
    }

    @ViewBuilder
    private func childrenCard(_ detail: KanbanTaskResult) -> some View {
        if !detail.children.isEmpty {
            VStack(alignment: .leading, spacing: LK.Spacing.sm) {
                heading("Waiting on This")
                ForEach(detail.children) { linkedRow($0) }
            }
            .lkSoftCard(padding: 16)
        }
    }

    private func linkedRow(_ other: KanbanLinked) -> some View {
        NavigationLink {
            TaskDetailView(gateway: gateway, boardSlug: boardSlug, taskId: other.id, board: known)
        } label: {
            HStack(spacing: LK.Spacing.md) {
                Image(systemName: KanbanBoard.symbol(other.status)).foregroundStyle(KanbanBoard.tint(other.status)).frame(width: iconWidth)
                Text(other.title).foregroundStyle(.primary).lineLimit(2).multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(other.title), \(label(other.status))")
        }
        .buttonStyle(.lkPressable)
    }

    // MARK: - Comments, work, history

    /// You (your name, or "user" before you chose one), an agent's name, or as Hermes has it.
    private func author(_ who: String) -> String {
        if gateway.isMe(who) { return "You" }
        return KanbanBoard.agentName(who, among: gateway.profiles) ?? who
    }

    private func ago(_ seconds: Double) -> String {
        Date(timeIntervalSince1970: seconds).formatted(.relative(presentation: .named))
    }

    private func commentsCard(_ detail: KanbanTaskResult) -> some View {
        VStack(alignment: .leading, spacing: LK.Spacing.md) {
            heading(detail.comments.isEmpty ? "Comments" : "Comments · \(detail.comments.count)")
            if detail.comments.isEmpty {
                Text("None yet. Agents read them when they work on the task.")
                    .font(LK.Typography.subheadline).foregroundStyle(.secondary)
            }
            ForEach(detail.comments) { comment in
                let agent = TaskAgent(comment.author, on: gateway)
                HStack(alignment: .top, spacing: LK.Spacing.sm) {
                    if agent.known && !typeSize.isAccessibilitySize { TaskAgentAvatar(agent: agent, size: 28) }
                    VStack(alignment: .leading, spacing: 3) {
                        LKFlow(spacing: 6, lineSpacing: 0) {
                            Text(author(comment.author)).font(LK.Typography.subheadline.weight(.semibold))
                            Text(ago(comment.created_at)).font(LK.Typography.caption).foregroundStyle(.secondary)
                        }
                        TaskLongText(text: comment.body, font: LK.Typography.callout)
                    }
                }
            }
        }
        .lkSoftCard(padding: 16)
    }

    @ViewBuilder
    private func workCard(_ detail: KanbanTaskResult) -> some View {
        let runs = Array(detail.runs.reversed())
        if !runs.isEmpty || detail.has_log == true {
            VStack(alignment: .leading, spacing: LK.Spacing.md) {
                heading("Work So Far")
                ForEach(allRuns ? runs : Array(runs.prefix(3))) { runRow($0) }
                if runs.count > 3 {
                    TaskMoreButton(allRuns ? "Show Fewer" : "Show All \(runs.count)") {
                        withAnimation(LK.Motion.respecting(reduceMotion, LK.Motion.snap)) { allRuns.toggle() }
                    }
                }
                if detail.has_log == true {
                    LKPillButton("Log", systemImage: "text.alignleft") { showingLog = true }
                }
            }
            .lkSoftCard(padding: 16)
        }
    }

    private func runRow(_ run: KanbanRun) -> some View {
        let outcome = (run.outcome ?? run.status).replacingOccurrences(of: "_", with: " ")
        let time = run.started_at.map { start in
            run.ended_at.map { "\(ago(start)) · \(KanbanBoard.duration($0 - start))" } ?? "started \(ago(start))"
        }
        return VStack(alignment: .leading, spacing: 3) {
            LKFlow(spacing: 6, lineSpacing: 0) {
                Text(KanbanBoard.agentName(run.profile, among: gateway.profiles) ?? "Run \(run.id)")
                    .font(LK.Typography.subheadline.weight(.semibold))
                Text(outcome.prefix(1).uppercased() + outcome.dropFirst())
                    .font(LK.Typography.caption.weight(.semibold))
                    .foregroundStyle(run.ended_at == nil ? AnyShapeStyle(LK.Palette.accent) : AnyShapeStyle(.secondary))
                if let time { Text(time).font(LK.Typography.caption).foregroundStyle(.secondary) }
            }
            if let summary = run.summary, !summary.isEmpty { TaskLongText(text: summary, font: LK.Typography.callout, lines: 5) }
            if let error = run.error, !error.isEmpty {
                Text(error).font(LK.Typography.caption).foregroundStyle(LK.Palette.danger).lineLimit(4).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder
    private func historyCard(_ detail: KanbanTaskResult) -> some View {
        if !detail.events.isEmpty {
            DisclosureGroup(isExpanded: $historyOpen) {
                VStack(alignment: .leading, spacing: LK.Spacing.sm) {
                    ForEach(detail.events.reversed()) { event in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(event.summary).font(LK.Typography.callout).lineLimit(3)
                            Text(ago(event.created_at)).font(LK.Typography.caption).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, LK.Spacing.sm)
            } label: {
                heading("History").foregroundStyle(.primary)
            }
            .tint(.secondary)
            .lkSoftCard(padding: 16)
        }
    }

    // MARK: - Writing to it

    @ViewBuilder
    private var composer: some View {
        if let task = detail?.task, task.status != KanbanBoard.archived {
            let answers = waitsForYou(task)
            VStack(alignment: .leading, spacing: 0) {
                if answers {
                    Button {
                        withAnimation(LK.Motion.respecting(reduceMotion, LK.Motion.snap)) { continues.toggle() }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: continues ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(continues ? AnyShapeStyle(LK.Palette.accent) : AnyShapeStyle(.secondary))
                            Text("Continue After This").foregroundStyle(.primary)
                        }
                        .font(LK.Typography.subheadline.weight(.medium))
                        .padding(.horizontal, 14)
                        .frame(minHeight: 34)
                        .glassEffect(LK.Glass.control, in: Capsule())
                        .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(continues ? .isSelected : [])
                    .accessibilityHint("On: the task goes on once you've sent this. Off: it's only a comment.")
                }
                LKTextField(prompt(task, answers), text: $comment, style: .glass, axis: .vertical,
                            trailing: AnyView(sendButton(answers && continues)), focus: $composing)
            }
            .padding(.horizontal, LK.Spacing.lg)
            .padding(.top, LK.Spacing.lg)
            .padding(.bottom, LK.Spacing.sm)
            // The cards fade out behind it, so their words don't show through.
            .background {
                LinearGradient(stops: [.init(color: LK.Canvas.page.opacity(0), location: 0), .init(color: LK.Canvas.page.opacity(0.94), location: 0.35)],
                               startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea(edges: .bottom)
                    .allowsHitTesting(false)
            }
        }
    }

    private func waitsForYou(_ task: KanbanCard) -> Bool {
        ["blocked", "review"].contains(task.status) && allows("ready", task)
    }

    private func prompt(_ task: KanbanCard, _ answers: Bool) -> String {
        guard answers, continues else { return "Add a comment" }
        return task.status == "review" ? "What should change?" : "Your answer"
    }

    private func sendButton(_ answers: Bool) -> some View {
        Button { send(answering: answers) } label: {
            Group {
                if sending { ProgressView() } else { Image(systemName: "arrow.up.circle.fill").font(.system(size: 30)) }
            }
            .frame(width: 44, height: 44)
            .foregroundStyle(LK.Palette.accent)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(-6)  // easy to hit, without a taller field
        .disabled(sending || clean(comment).isEmpty)
        .opacity(clean(comment).isEmpty ? 0.4 : 1)
        .accessibilityLabel(answers ? "Send and Continue" : "Send Comment")
    }

    private func clean(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func send(answering: Bool) {
        let text = clean(comment)
        guard !text.isEmpty, !sending else { return }
        // The same words again after a lost reply: the same comment, not a second one.
        let say = words.flatMap { $0.unsure && $0.text == text && $0.continues == answering ? $0 : nil } ?? TaskWords(text, continues: answering)
        words = say
        sending = true
        Task {
            defer { sending = false }
            do {
                try await say.send(to: taskId, on: boardSlug, known: detail?.comments, through: gateway)
                if say.askedAgain {
                    unsure = TaskWords.askedAgainWords  // your words stay, for you to decide
                } else {
                    comment = ""
                    composing = false
                    changes += 1
                }
                await load()
            } catch {
                if say.unsure {
                    unsure = TaskWords.unsureWords
                    if gateway.isOnline { await load() }  // it may be there already; else when it's back
                } else {
                    problem = plain(error)
                }
            }
        }
    }

    /// Loaded again after a lost reply: words that arrived after all aren't left in the field, where they'd be
    /// taken for the answer to the next question.
    private func settle(_ now: KanbanTaskResult) {
        guard let said = words, said.settled(by: now, on: gateway) else { return }
        words = nil
        if clean(comment) == said.text {
            comment = ""
            composing = false
        }
        if unsure == TaskWords.unsureWords { unsure = nil }
        notice = said.continues ? "Your answer arrived." : "Your comment arrived."
    }

    // MARK: - Changes

    private var unsureTitle: String {
        unsure == TaskWords.askedAgainWords ? "It's Waiting for Something New" : "It May Have Been Added"
    }

    /// "Stop Ada?", when moving it there stops someone's work.
    private func stopQuestion(to status: String) -> TaskStop? {
        TaskStop.question(detail.map { [$0.task] } ?? [], to: status, in: known) { KanbanBoard.agentName($0, among: gateway.profiles) }
    }

    /// Asks first when it stops an agent's work (`asked`: it has).
    private func move(to status: String, note: String? = nil, asked: Bool = false) {
        if !asked, let question = stopQuestion(to: status) {
            stopping = TaskStopping(question: question) { move(to: status, note: note, asked: true) }
            return
        }
        change("move") { try await gateway.moveTask(taskId, on: boardSlug, to: status, note: note) }
    }

    private func edit(_ edit: KanbanEdit) {
        change("edit") { try await gateway.editTask(taskId, on: boardSlug, edit) }
    }

    private func change(_ name: String, _ action: @escaping () async throws -> Void) {
        guard busy == nil else { return }
        busy = name
        notice = nil
        Task {
            defer { busy = nil }
            do {
                try await action()
                changes += 1
            } catch {
                problem = plain(error)
            }
            await load()
        }
    }

    /// The tasks it waits on, as picked: the new ones linked, the others let go.
    private func waits(on picked: Set<String>) {
        let now = Set(detail?.parents.map(\.id) ?? [])
        guard picked != now else { return }
        change("waits") {
            for id in picked.subtracting(now).sorted() { try await gateway.linkTask(taskId, on: boardSlug, waitsOn: id) }
            for id in now.subtracting(picked).sorted() { try await gateway.linkTask(taskId, on: boardSlug, waitsOn: id, remove: true) }
        }
    }

    private func assist(_ action: String) {
        guard busy == nil else { return }
        busy = action
        notice = action == "estimate" ? "Working out the size…" : nil
        Task {
            defer { busy = nil }
            do {
                let got = try await gateway.assistTask(taskId, on: boardSlug, action)
                if !got.ok {
                    notice = got.reason.map { "That didn't work: \($0)" } ?? "Hermes couldn't do that just now."
                } else if action == "estimate" {
                    notice = estimate(got)
                } else {
                    changes += 1
                    let made = got.made ?? 0
                    notice = action == "specify" ? "Written up. Have a look at the description."
                        : made > 0 ? "Split into \(made) task\(made == 1 ? "" : "s")." : "Hermes kept it as one task."
                }
            } catch {
                notice = nil
                problem = plain(error)
            }
            if action != "estimate" { await load() }
        }
    }

    private func estimate(_ got: KanbanAssistResult) -> String {
        let size = ["S": "Small", "M": "Medium", "L": "Large"][got.size ?? ""]
        let tokens = got.tokens.flatMap { $0 > 0 ? "about \(LKModelText.context($0) ?? "\($0)") tokens" : nil }
        let first = [size, tokens].compactMap { $0 }.joined(separator: ", ")
        return [first.isEmpty ? "No estimate" : first.prefix(1).uppercased() + first.dropFirst(), got.why]
            .compactMap { $0 }.joined(separator: ". ") + (got.why == nil ? "." : "")
    }

    private func delete() {
        busy = "delete"
        leaving = true
        Task {
            defer { busy = nil }
            do {
                try await gateway.deleteTask(taskId, on: boardSlug)
                dismiss()
            } catch {
                leaving = false
                problem = plain(error)
            }
        }
    }

    /// Something this plugin version doesn't know yet reads as that.
    private func plain(_ error: Error) -> String {
        if (error as? HostError)?.code == "INVALID_MESSAGE" { return "Update the Lekora plugin on your Hermes instance to do that." }
        return error.localizedDescription
    }

    private func load() async {
        guard !leaving else { return }
        do {
            if known == nil { ownBoard = try? await gateway.kanbanBoard(boardSlug) }
            let got = try await gateway.kanbanTask(taskId, board: boardSlug)
            guard !leaving else { return }
            detail = got
            failure = nil
            settle(got)
        } catch is CancellationError {
        } catch {
            guard !leaving else { return }
            failure = error.localizedDescription
            if (error as? HostError)?.code == "UNKNOWN_TASK" { detail = nil }  // deleted elsewhere
        }
    }

    // MARK: - Menu and sheets

    // Flat: choices in a submenu of a toolbar menu didn't run (seen in the simulator).
    private func actionsMenu(_ task: KanbanCard) -> some View {
        Menu {
            Section {
                Button("Edit", systemImage: "pencil") { editing = task }.disabled(known == nil)
                if task.status != KanbanBoard.archived {
                    Button("Assign To…", systemImage: "person") { assigning = true }
                }
                if task.status == "running" {
                    Button("Stop…", systemImage: "stop.circle") { confirmingStop = true }
                }
            }
            if let known {
                Section {
                    ForEach(KanbanBoard.moves(for: task, in: known).filter { $0 != KanbanBoard.archived }, id: \.self) { status in
                        Button(KanbanBoard.moveTitle(status, from: task.status, in: known), systemImage: KanbanBoard.symbol(status)) {
                            if status == "blocked" { blocking = true } else { move(to: status) }
                        }
                    }
                }
            }
            Section {
                Button("Estimate Size (Uses a Little AI)", systemImage: "ruler") { assist("estimate") }
            }
            Section {
                if task.status != KanbanBoard.archived {
                    Button(task.status == "running" ? "Archive…" : "Archive", systemImage: "archivebox") { move(to: KanbanBoard.archived) }
                }
                if task.status != "running" {
                    Button("Delete…", systemImage: "trash", role: .destructive) { confirmingDelete = true }
                }
            }
        } label: {
            Label("Actions", systemImage: "ellipsis")
        }
        .disabled(busy != nil)
    }

    private func dialogs<V: View>(_ content: V) -> some View {
        content
            .confirmationDialog("Stop this task?", isPresented: $confirmingStop, titleVisibility: .visible) {
                Button("Stop", role: .destructive) {
                    change("stop") { try await gateway.stopTask(taskId, on: boardSlug) }
                }
            } message: {
                Text("Hermes stops the agent working on it. The task then waits under “Waiting for Your Answer” until you move it on.")
            }
            .confirmationDialog("Delete this task?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) { delete() }
            } message: {
                Text("It and its comments leave the board for good. Archive keeps it out of the way instead.")
            }
            .confirmationDialog("Remove this file?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                                titleVisibility: .visible, presenting: removing) { file in
                Button("Remove", role: .destructive) {
                    change("file") { try await gateway.removeTaskFile(file, from: taskId, on: boardSlug) }
                }
            } message: { file in
                Text("“\(file.name)” is deleted from the task on the Hermes instance.")
            }
            // One question for one an agent is working on: it says that too.
            .alert(TaskStop.waitingTitle(stopQuestion(to: "blocked")), isPresented: $blocking) {
                let stop = stopQuestion(to: "blocked")
                TextField("What it's waiting for (optional)", text: $reason)
                Button("Cancel", role: .cancel) { reason = "" }
                Button(stop?.button ?? "Move", role: stop == nil ? nil : .destructive) {
                    let words = clean(reason)
                    reason = ""
                    move(to: "blocked", note: words.isEmpty ? nil : words, asked: stop != nil)
                }
            } message: {
                Text(TaskStop.waitingWords(stopQuestion(to: "blocked")))
            }
            .modifier(TaskStopQuestion(asking: $stopping))
            .alert(unsureTitle, isPresented: Binding(get: { unsure != nil }, set: { if !$0 { unsure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(unsure ?? "")
            }
            .alert("Couldn't Do That", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(problem ?? "")
            }
    }

    private func sheets<V: View>(_ content: V) -> some View {
        content
            .sheet(item: $editing) { task in
                if let known {
                    TaskEditorView(gateway: gateway, board: known, task: task) { _ in
                        changes += 1
                        Task { await load() }
                    }
                }
            }
            .sheet(isPresented: $assigning) {
                TaskAgentSheet(gateway: gateway, current: detail?.task.assignee, tasks: detail.map { [$0.task] } ?? []) { agent in
                    guard let task = detail?.task, agent != task.assignee else { return }
                    change("assign") {
                        try await gateway.assignTask(taskId, on: boardSlug, to: agent, stopFirst: task.status == "running")
                    }
                }
            }
            .sheet(isPresented: $pickingDue) {
                TaskDueSheet(current: detail?.task.due_at) { due in edit(KanbanEdit(due: .some(due))) }
            }
            .sheet(isPresented: $pickingModel) {
                TaskModelSheet(gateway: gateway, current: detail.flatMap { TaskModelChoice($0.task.model, provider: $0.task.provider) }) { choice in
                    edit(KanbanEdit(model: .some(choice?.model), provider: choice?.provider))
                }
            }
            .sheet(isPresented: $pickingWaits) {
                if let known {
                    TaskPickSheet(gateway: gateway, board: known, excluding: taskId,
                                  chosen: Set(detail?.parents.map(\.id) ?? [])) { waits(on: $0) }
                }
            }
            .sheet(isPresented: $showingLog) {
                TaskLogSheet(gateway: gateway, board: boardSlug, taskId: taskId)
            }
    }
}

/// "Show more": small words, easy to hit.
private struct TaskMoreButton: View {
    let title: String
    let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title).font(LK.Typography.subheadline.weight(.semibold)).foregroundStyle(LK.Palette.accent)
                .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, -10)
    }
}

/// Words an agent or a person wrote, as Markdown; long ones are folded.
private struct TaskLongText: View {
    let text: String
    var font = LK.Typography.body
    var lines = 10
    @State private var open = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var long: Bool {
        text.count > lines * 55 || text.split(separator: "\n", omittingEmptySubsequences: false).count > lines
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(LKMessageBubble.markdown(text.trimmingCharacters(in: .whitespacesAndNewlines)))
                .font(font)
                .lineLimit(long && !open ? lines : nil)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if long {
                TaskMoreButton(open ? "Show Less" : "Show More") {
                    withAnimation(LK.Motion.respecting(reduceMotion, LK.Motion.snap)) { open.toggle() }
                }
            }
        }
    }
}

/// When it's due: a day, or none.
private struct TaskDueSheet: View {
    let current: Double?
    let pick: (Double?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var day = Date()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: LK.Spacing.lg) {
                    DatePicker("Due", selection: $day, displayedComponents: .date)
                        .datePickerStyle(.graphical)
                        .tint(LK.Palette.accent)
                        .lkSoftCard()
                    LKPrimaryButton("Set Due Date") {
                        dismiss()
                        pick(KanbanBoard.endOfDay(day).timeIntervalSince1970.rounded())
                    }
                    if current != nil {
                        LKSecondaryButton("Remove Due Date", systemImage: "calendar.badge.minus") {
                            dismiss()
                            pick(nil)
                        }
                    }
                }
                .padding(LK.Spacing.lg)
            }
            .background(LK.Canvas.page.ignoresSafeArea())
            .navigationTitle("Due")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .onAppear { if let date = KanbanBoard.date(current) { day = date } }
        }
        .presentationDetents([.large])
    }
}

/// The end of what the worker printed.
private struct TaskLogSheet: View {
    let gateway: GatewayClient
    let board: String
    let taskId: String
    @Environment(\.dismiss) private var dismiss
    @State private var log: KanbanLogResult?
    @State private var problem: String?
    @State private var loading = false

    var body: some View {
        NavigationStack {
            Group {
                if let log {
                    ScrollView {
                        VStack(alignment: .leading, spacing: LK.Spacing.md) {
                            if log.truncated {
                                Text("Only the end is shown.").font(LK.Typography.footnote).foregroundStyle(.secondary)
                            }
                            Text(log.text.isEmpty ? "Nothing yet." : log.text)
                                .font(.footnote.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(LK.Spacing.lg)
                    }
                    .defaultScrollAnchor(.bottom)
                } else {
                    LKPage {
                        if let problem { LKEmpty.failed("Couldn't Load the Log", problem) { Task { await load() } } } else { LKLoading() }
                    }
                }
            }
            .background(LK.Canvas.page.ignoresSafeArea())
            .navigationTitle("Log")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .navigation) {
                    Button { Task { await load() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }.disabled(loading)
                }
            }
            .task { await load() }
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            log = try await gateway.taskLog(taskId, on: board)
            problem = nil
        } catch is CancellationError {
        } catch {
            if log == nil {
                problem = (error as? HostError)?.code == "INVALID_MESSAGE"
                    ? "Update the Lekora plugin on your Hermes instance to do that." : error.localizedDescription
            }
        }
    }
}
