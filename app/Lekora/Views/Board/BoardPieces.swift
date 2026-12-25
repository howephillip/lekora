import SwiftUI

// The Board's pieces (docs/kanban.md), in Home's look: task cards, the tiles at the top, small facts,
// and the sheets for answering, picking an agent and picking tasks. First, what the Board's, Cron Jobs' and
// Skills' forms share: adding once when a reply is lost, and leaving or saving without losing words.

// MARK: - Trying again (docs/protocol.md, "Trying again")

extension GatewayClient {
    var isOnline: Bool { if case .connected = state { return true } else { return false } }
}

/// Adds one thing, once: when the reply was lost it may be there already, so trying again looks first, and
/// sends the same id again (a plugin that knows it answers with what it added the first time).
@MainActor
final class OneAdd: ObservableObject {
    let id = UUID().uuidString
    /// The last try may have worked, though its reply never came.
    @Published private(set) var unsure = false

    /// `look`: what was added after all, if it's there now.
    func add<Thing>(on gateway: GatewayClient, look: () async throws -> Thing?, send: (String) async throws -> Thing) async throws -> Thing {
        if unsure, let there = try await look() {
            unsure = false
            return there
        }
        // Not sent at all: nothing to wonder about.
        guard gateway.isOnline else { throw HostError(code: "DISCONNECTED", reason: "Not connected to the Hermes instance.") }
        do {
            let made = try await send(id)
            unsure = false
            return made
        } catch {
            unsure = Self.replyLost(error)
            throw error
        }
    }

    /// The connection dropped, or no answer came: it may have been done all the same.
    static func replyLost(_ error: Error) -> Bool {
        guard let refusal = error as? HostError else { return true }
        return ["DISCONNECTED", "TIMEOUT"].contains(refusal.code)
    }
}

/// What you send a task: a comment, or the answer it waits for.
@MainActor
final class TaskWords {
    let text: String
    let continues: Bool
    private let adding = OneAdd()
    private var before: Set<Int>?
    /// They arrived the first time and the task went on, and it has stopped with something new since. These
    /// words were never about that, so nothing is answered with them.
    private(set) var askedAgain = false

    init(_ text: String, continues: Bool) {
        self.text = text
        self.continues = continues
    }

    var unsure: Bool { adding.unsure }
    static let unsureWords = "The connection dropped before Hermes answered. Send it again: Lekora looks at the task first, so it isn't there twice."
    static let askedAgainWords = "Your answer arrived the first time, and the task went on. It's waiting for something new now: have a look, then send your answer."

    /// The task has loaded again: did these words arrive after all, so there's nothing left to send?
    func settled(by now: KanbanTaskResult, on gateway: GatewayClient) -> Bool {
        guard unsure, let comment = arrived(in: now, on: gateway) else { return false }
        return !continues || Self.wentOn(now, since: comment)
    }

    /// The comment an earlier try left.
    private func arrived(in now: KanbanTaskResult, on gateway: GatewayClient) -> KanbanComment? {
        guard let before else { return nil }
        return now.comments.first { !before.contains($0.id) && $0.body == text && gateway.isMe($0.author) }
    }

    /// Whether the task has gone on since that answer, even if it's waiting again now.
    nonisolated static func wentOn(_ now: KanbanTaskResult, since answer: KanbanComment) -> Bool {
        if !["blocked", "review"].contains(now.task.status) { return true }
        return now.events.contains {
            ["unblocked", "review_reopened", "status", "claimed"].contains($0.kind) && $0.created_at >= answer.created_at
        }
    }

    /// `known`: the comments there now, when the page shows them.
    @discardableResult
    func send(to taskId: String, on board: String, known: [KanbanComment]? = nil, through gateway: GatewayClient) async throws -> KanbanCard {
        if before == nil {
            if let known { before = Set(known.map(\.id)) } else {
                before = Set(try await gateway.kanbanTask(taskId, board: board).comments.map(\.id))
            }
        }
        return try await adding.add(on: gateway) { () -> KanbanCard? in
            let now = try await gateway.kanbanTask(taskId, board: board)
            guard let comment = arrived(in: now, on: gateway) else { return nil }
            guard continues, ["blocked", "review"].contains(now.task.status) else { return now.task }
            if Self.wentOn(now, since: comment) {
                askedAgain = true
                return now.task
            }
            // Said, but it never went on.
            return try await gateway.moveTask(taskId, on: board, to: "ready")
        } send: { id in
            try await continues ? gateway.answerTask(taskId, on: board, text, requestId: id)
                : gateway.commentOnTask(taskId, on: board, text, requestId: id)
        }
    }
}

extension GatewayClient {
    /// You on the board: your name, or "user" before you chose one.
    func isMe(_ author: String) -> Bool { author == "user" || (userName?.isEmpty == false && author == userName) }
}

// MARK: - Leaving and saving a form

/// Cancel in a form: asks first when something was typed or changed.
struct FormCancelButton: View {
    let changed: Bool
    let close: () -> Void
    @State private var asking = false

    var body: some View {
        Button("Cancel") { if changed { asking = true } else { close() } }
            // On the button, so the question points at it.
            .confirmationDialog("Discard your changes?", isPresented: $asking, titleVisibility: .visible) {
                Button("Discard Changes", role: .destructive, action: close)
                Button("Keep Editing", role: .cancel) {}
            }
    }
}

/// Something you changed that was changed elsewhere too since you opened it.
struct EditClash: Identifiable, Equatable {
    let id: String
    /// "Description".
    let title: String
    let mine: String
    let newer: String
}

/// Changed on both sides: shows both and asks which to keep, one thing at a time.
struct EditClashSheet: View {
    /// "This task".
    let what: String
    /// Several copies, which may have differed all along: then nobody need have changed anything.
    var copies = false
    let clashes: [EditClash]
    /// The ids where the newer one stays.
    let done: (Set<String>) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var keepsMine: [String: Bool] = [:]

    var body: some View {
        NavigationStack {
            LKPage {
                Text(copies ? "What's there now isn't the version you opened. Which one should stay?"
                     : "\(what) was changed somewhere else while you were editing. Which one should stay?")
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                ForEach(clashes) { clash in
                    if !clash.title.isEmpty { LKSectionTitle(clash.title) }
                    choice(clash, mine: true)
                    choice(clash, mine: false)
                }
            }
            .lkBottomBar {
                LKPrimaryButton("Save") {
                    dismiss()
                    done(Set(clashes.map(\.id).filter { keepsMine[$0] == false }))
                }
                .disabled(keepsMine.count < clashes.count)
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)  // always in reach, without covering the page
            }
            .navigationTitle(copies ? "Different Version" : "Changed Elsewhere")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Back") { dismiss() } } }
        }
    }

    private func choice(_ clash: EditClash, mine: Bool) -> some View {
        let on = keepsMine[clash.id] == mine
        let text = mine ? clash.mine : clash.newer
        let title = mine ? "Keep Mine" : copies ? "Keep What's There" : "Keep the Newer One"
        return VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            Button { keepsMine[clash.id] = mine } label: {
                HStack(spacing: LK.Spacing.md) {
                    Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.title3)
                        .foregroundStyle(on ? AnyShapeStyle(LK.Palette.accent) : AnyShapeStyle(.tertiary))
                        .contentTransition(.symbolEffect(.replace))
                    Text(title).font(LK.Typography.headline).foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(title)\(clash.title.isEmpty ? "" : ", \(clash.title)")")
            .accessibilityAddTraits(on ? .isSelected : [])
            if text.isEmpty { Text("Empty").foregroundStyle(.secondary) } else { ScheduleLongText(text: text, lines: 8) }
        }
        .lkSoftCard(padding: 16, tint: on ? LK.Palette.accent : nil)
    }
}

extension KanbanBoard {
    // The icon's family (docs/home-feed.md): no pink, no plain system blue.
    static let sand = Color.lkAdaptive(light: (0.72, 0.52, 0.18), dark: (0.96, 0.84, 0.54))
    static let ocean = Color.lkAdaptive(light: (0.24, 0.41, 0.66), dark: (0.47, 0.67, 0.86))
    static let plum = Color.lkAdaptive(light: (0.45, 0.37, 0.62), dark: (0.71, 0.62, 0.83))
    static let slate = Color.lkAdaptive(light: (0.27, 0.55, 0.73), dark: (0.56, 0.79, 0.90))

    static func tint(_ status: String) -> Color {
        switch status {
        case "triage": return sand
        case "scheduled": return slate
        case "ready": return ocean
        case "running": return LK.Palette.accent
        case "blocked": return LK.Palette.warning
        case "review": return plum
        case "done": return LK.Palette.success
        default: return .secondary
        }
    }
}

extension KanbanBoard.Lane {
    var tint: Color {
        switch self {
        case .needsYou: return LK.Palette.warning
        case .working: return LK.Palette.accent
        case .next: return KanbanBoard.ocean
        case .done: return LK.Palette.success
        }
    }
}

/// Who a task is for, as the Board draws it.
struct TaskAgent {
    let id: String?
    let name: String?
    let palette: Int?
    /// One of this instance's agents (some tasks name someone who isn't).
    let known: Bool

    @MainActor
    init(_ profileId: String?, on gateway: GatewayClient) {
        let id = profileId?.isEmpty == false ? profileId : nil
        self.id = id
        self.name = KanbanBoard.agentName(id, among: gateway.profiles)
        self.palette = id.flatMap { gateway.avatarPalettes[$0] }
        self.known = id.map { id in gateway.profiles.contains { $0.profile_id == id } } ?? false
    }
}

struct TaskAgentAvatar: View {
    let agent: TaskAgent
    var size: CGFloat = 40
    var working = false

    var body: some View {
        if agent.known, let id = agent.id {
            LKAgentAvatar(id: id, palette: agent.palette, size: size, working: working)
        } else {
            // Nobody's (or not an agent here): an empty seat.
            Circle()
                .strokeBorder(.tertiary, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                .overlay {
                    Image(systemName: "person.fill").font(.system(size: size * 0.4)).foregroundStyle(.tertiary)
                }
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }
}

/// The status in its colour ("To Sort Out").
struct TaskStatusPill: View {
    let status: String
    let label: String

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: KanbanBoard.symbol(status)).imageScale(.small).foregroundStyle(KanbanBoard.tint(status))
            Text(label).foregroundStyle(.primary.opacity(0.8)).multilineTextAlignment(.leading)
        }
        .font(LK.Typography.caption2Strong)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(KanbanBoard.tint(status).opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .fixedSize(horizontal: false, vertical: true)  // on two lines with very large text
    }
}

/// How many of the tasks it's made of are done.
struct TaskStepsRing: View {
    let steps: KanbanSteps
    var size: CGFloat = 13

    var body: some View {
        ZStack {
            Circle().stroke(.quaternary, lineWidth: 2.5)
            Circle().trim(from: 0, to: steps.total == 0 ? 0 : CGFloat(steps.done) / CGFloat(steps.total))
                .stroke(LK.Palette.success, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

// MARK: - A task as a card

/// One task as a soft card: its agent, what it is, the one thing worth knowing now (what it needs from
/// you, how it's going, what came out), and small facts. Buttons under it for what's next.
struct BoardTaskCard: View {
    let task: KanbanCard
    let agent: TaskAgent
    let statusLabel: String
    var query = ""
    /// Choosing several: whether it's chosen (nil: not choosing).
    var chosen: Bool?
    /// In a column: narrower, no status (the column says it).
    var inColumn = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private var big: Bool { typeSize.isAccessibilitySize }

    var body: some View {
        HStack(alignment: .top, spacing: LK.Spacing.md) {
            if let chosen {
                Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                    .font(.title2)
                    .foregroundStyle(chosen ? AnyShapeStyle(LK.Palette.accent) : AnyShapeStyle(.tertiary))
                    .contentTransition(.symbolEffect(.replace))
                    .frame(minWidth: inColumn ? 28 : 40)
            } else if !big && !inColumn {
                TaskAgentAvatar(agent: agent, working: task.status == "running")
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(query.isEmpty ? AttributedString(task.title) : LKChatText.highlighted(task.title, query: query))
                    .font(LK.Typography.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(big ? 5 : 3)
                    .multilineTextAlignment(.leading)
                middle
                facts
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(chosen == true ? .isSelected : [])
    }

    @ViewBuilder
    private var middle: some View {
        if let match = task.match {
            words(LKChatText.highlighted(LKChatText.preview(match), query: query), lines: 2)
        } else if task.status == "running" {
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
            if let summary = task.summary { words(AttributedString(LKChatText.preview(summary)), lines: 2) }
        } else if task.status == "blocked", let needs = task.needs, !needs.isEmpty {
            words(AttributedString(LKChatText.preview(needs)), lines: big ? 6 : 3)
        } else if task.status == "review" || task.status == "done", let summary = task.summary {
            words(AttributedString(LKChatText.preview(summary)), lines: 2)
        }
    }

    private func words(_ text: AttributedString, lines: Int) -> some View {
        Text(text)
            .font(LK.Typography.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(lines)
            .multilineTextAlignment(.leading)
    }

    private var facts: some View {
        LKFlow(spacing: 8, lineSpacing: 5) {
            if !inColumn { TaskStatusPill(status: task.status, label: statusLabel) }
            if let due = task.due_at, task.status != "done" {
                let late = KanbanBoard.isOverdue(task)
                fact(KanbanBoard.dueLabel(due), "calendar", late ? LK.Palette.danger : nil)
            }
            if task.priority > 0 { fact(KanbanBoard.priorityName(task.priority), "flag.fill", LK.Palette.warning) }
            if inColumn, let name = agent.name {
                HStack(spacing: 5) {
                    TaskAgentAvatar(agent: agent, size: 22, working: task.status == "running")
                    Text(name).lineLimit(1)
                }
            }
            if let steps = task.steps {
                HStack(spacing: 4) {
                    TaskStepsRing(steps: steps)
                    Text("\(steps.done) of \(steps.total)")
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(steps.done) of \(steps.total) steps done")
            } else if task.waits_on > 0 {
                fact("Waits on \(task.waits_on)", "link")
            }
            if let files = task.attachments, files > 0 { fact("\(files)", "paperclip").accessibilityElement(children: .ignore).accessibilityLabel(files == 1 ? "1 file" : "\(files) files") }
            if task.comments > 0 { fact("\(task.comments)", "bubble.left").accessibilityElement(children: .ignore).accessibilityLabel(task.comments == 1 ? "1 comment" : "\(task.comments) comments") }
            if !inColumn, let name = agent.name { Text(name).lineLimit(1) }
            if task.status == "done" || task.status == KanbanBoard.archived, let when = KanbanBoard.date(task.completed_at ?? task.created_at) {
                Text(LKTime.listLabel(when))
            }
        }
        .font(LK.Typography.caption)
        .foregroundStyle(.secondary)
        .padding(.top, 1)
    }

    private func fact(_ text: String, _ symbol: String, _ tint: Color? = nil) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).imageScale(.small)
            Text(text).lineLimit(big ? 2 : 1)
        }
        .fontWeight(tint == nil ? .regular : .semibold)
        .foregroundStyle(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.secondary))
    }
}

// MARK: - The top of the Board

/// "33 Needs You": one of the four numbers at the top; tapping shows only those.
struct BoardLaneTile: View {
    let lane: KanbanBoard.Lane
    let count: Int
    /// Under the number instead of the lane's name ("Done Today").
    var title: String?
    let selected: Bool
    let dimmed: Bool
    let action: () -> Void

    var body: some View {
        LKStatTile(lane.symbol, tint: lane.tint, value: "\(count)", title: title ?? lane.title, quiet: count == 0,
                   selected: selected, dimmed: dimmed, action: action)
    }
}

// MARK: - Sheets

/// Answering what a blocked task waits for, straight from the board.
struct TaskAnswerSheet: View {
    let gateway: GatewayClient
    let board: String
    let task: KanbanCard
    let answered: (KanbanCard) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var sending = false
    @State private var problem: String?
    /// The answer on its way, kept while it's unsure whether it arrived.
    @State private var words: TaskWords?
    /// The task as it is now, when it's waiting for something new.
    @State private var asked: KanbanCard?
    @FocusState private var focused: Bool

    private var clean: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        let agent = TaskAgent(task.assignee, on: gateway)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: LK.Spacing.lg) {
                    HStack(alignment: .top, spacing: LK.Spacing.md) {
                        TaskAgentAvatar(agent: agent, size: 48)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(task.title).font(LK.Typography.headline)
                            if let name = agent.name {
                                Text(name).font(LK.Typography.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if let needs = (asked ?? task).needs, !needs.isEmpty {
                        Text(LKMessageBubble.markdown(needs))
                            .font(LK.Typography.callout)
                            .textSelection(.enabled)
                            .lkSoftCard(tint: LK.Palette.warning)
                    }
                    TextField("Your answer", text: $text, axis: .vertical)
                        .lineLimit(3...10)
                        .focused($focused)
                        .lkSoftCard()
                    if let problem { LKNotice(.warning, problem) }
                    LKPrimaryButton(sending ? "Sending…" : "Send and Continue", systemImage: "arrow.up") { send() }
                        .disabled(clean.isEmpty || sending)
                    Text(agent.known ? "\(agent.name ?? "The agent") gets your answer and the task goes on."
                                     : "No agent has this task, so nobody picks it up until you choose one.")
                        .font(LK.Typography.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(LK.Spacing.lg)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(LK.Canvas.page.ignoresSafeArea())
            .navigationTitle("Answer")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { FormCancelButton(changed: !clean.isEmpty) { dismiss() } }
            }
        }
        .onAppear { focused = true }
        .interactiveDismissDisabled(!clean.isEmpty)
    }

    private func send() {
        let say = words.flatMap { $0.unsure && $0.text == clean ? $0 : nil } ?? TaskWords(clean, continues: true)
        words = say
        sending = true
        problem = nil
        Task {
            defer { sending = false }
            do {
                let card = try await say.send(to: task.id, on: board, through: gateway)
                if say.askedAgain {
                    asked = card
                    problem = TaskWords.askedAgainWords
                } else {
                    answered(card)
                    dismiss()
                }
            } catch {
                problem = say.unsure ? "It may have been added. \(TaskWords.unsureWords)" : error.localizedDescription
            }
        }
    }
}

/// Moving or archiving a task that's being worked on stops that work: asked first, like giving it away.
struct TaskStop: Equatable {
    let title: String
    let words: String
    /// "Stop and Move".
    let button: String

    /// nil when nobody is stopped: none of them is being worked on.
    static func question(_ tasks: [KanbanCard], to status: String, in board: KanbanBoardResult?, name: (String?) -> String?) -> TaskStop? {
        let stopped = tasks.filter { $0.status == "running" }
        guard status != "running", let first = stopped.first else { return nil }
        let who = workers(stopped, name: name)
        let archive = status == KanbanBoard.archived
        let it = stopped.count == 1 ? "it" : "them"
        let doing = archive ? "Archiving \(it)" : "Moving \(it) to \(KanbanBoard.place(status, in: board))"
        let now = stopped.count == 1 ? "\(who) is working on “\(first.title)” now."
            : "\(stopped.count) of these tasks are being worked on now, by \(who)."
        return TaskStop(title: "Stop \(who)?", words: "\(now) \(doing) stops that work.", button: archive ? "Stop and Archive" : "Stop and Move")
    }

    /// Moving to “Waiting for Your Answer” asks what it waits for. With `stop`, about stopping the work in the
    /// same question.
    static func waitingTitle(_ stop: TaskStop?) -> String { stop?.title ?? "What Is It Waiting For?" }
    static func waitingWords(_ stop: TaskStop?) -> String {
        stop?.words ?? "It goes under “Waiting for Your Answer” until you answer it or move it on."
    }

    /// "Ada and Bo".
    static func workers(_ tasks: [KanbanCard], name: (String?) -> String?) -> String {
        tasks.map { name($0.assignee) ?? "An agent" }
            .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            .formatted(.list(type: .and))
    }
}

/// A move that waits for the answer to "Stop Ada?".
struct TaskStopping {
    let question: TaskStop
    let go: @MainActor () -> Void
}

struct TaskStopQuestion: ViewModifier {
    @Binding var asking: TaskStopping?

    func body(content: Content) -> some View {
        content
            .alert(asking?.question.title ?? "", isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }),
                   presenting: asking) { stopping in
                Button(stopping.question.button, role: .destructive) { stopping.go() }
                Button("Cancel", role: .cancel) {}
            } message: { Text($0.question.words) }
    }
}

/// Picking an agent for a task: one tap.
struct TaskAgentSheet: View {
    @ObservedObject var gateway: GatewayClient
    var title = "Who's It For?"
    let current: String?
    /// The tasks it's for, as they are now: taking one from an agent that's working on it asks first.
    var tasks: [KanbanCard] = []
    let pick: (String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var asking: Handover?

    /// Work that stops when the tasks go to someone else.
    struct Handover: Equatable {
        let to: String?
        let title: String
        let words: String
    }

    /// nil when nobody is stopped: none is being worked on, or it already has that agent.
    static func handover(_ tasks: [KanbanCard], to agent: String?, name: (String?) -> String?) -> Handover? {
        let stopped = tasks.filter { $0.status == "running" && $0.assignee != agent }
        guard let first = stopped.first else { return nil }
        let who = TaskStop.workers(stopped, name: name)
        let next = agent.flatMap { name($0) }
        let after = next.map { "\($0) starts over from what's on the task." } ?? "Nobody picks it up until you choose an agent."
        if tasks.count == 1 {
            return Handover(to: agent, title: "Stop \(who)?", words: "\(who) is working on “\(first.title)” now. Giving it to \(next ?? "nobody") stops that work. \(after)")
        }
        return Handover(to: agent, title: "Stop \(who)?",
                        words: stopped.count == 1 ? "\(who) is working on “\(first.title)” now. Giving it to \(next ?? "nobody") stops that work."
                            : "\(stopped.count) of these tasks are being worked on now, by \(who). Giving them to \(next ?? "nobody") stops that work.")
    }

    private func choose(_ agent: String?) {
        if let handover = Self.handover(tasks, to: agent, name: { KanbanBoard.agentName($0, among: gateway.profiles) }) {
            asking = handover
        } else {
            dismiss()
            pick(agent)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: LK.Spacing.sm) {
                    ForEach(gateway.profiles) { agent in
                        Button { choose(agent.profile_id) } label: {
                            HStack {
                                LKAgentPickRow(.init(id: agent.profile_id, palette: gateway.avatarPalettes[agent.profile_id],
                                                     name: agent.name, detail: agent.description))
                                if agent.profile_id == current { check }
                            }
                            .lkSoftCard(padding: 10)
                        }
                        .buttonStyle(.lkPressable)
                    }
                    Button { choose(nil) } label: {
                        HStack(spacing: LK.Spacing.md) {
                            TaskAgentAvatar(agent: TaskAgent(nil, on: gateway), size: 44)
                            Text("Nobody yet").font(LK.Typography.headline).foregroundStyle(.primary)
                            Spacer()
                            if current == nil { check }
                        }
                        .lkSoftCard(padding: 10)
                    }
                    .buttonStyle(.lkPressable)
                }
                .padding(LK.Spacing.lg)
            }
            .background(LK.Canvas.page.ignoresSafeArea())
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .alert(asking?.title ?? "", isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }), presenting: asking) { handover in
                Button("Stop and Hand Over", role: .destructive) {
                    dismiss()
                    pick(handover.to)
                }
                Button("Cancel", role: .cancel) {}
            } message: { Text($0.words) }
        }
        .presentationDetents([.medium, .large])
    }

    private var check: some View {
        Image(systemName: "checkmark.circle.fill").font(.title3).foregroundStyle(LK.Palette.accent)
            .accessibilityLabel("Now")
    }
}

/// Picking the tasks another one waits on: searches every task.
struct TaskPickSheet: View {
    let gateway: GatewayClient
    let board: KanbanBoardResult
    /// Not offered (the task itself).
    var excluding: String?
    let chosen: Set<String>
    let done: (Set<String>) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var picked: Set<String> = []
    @State private var query = ""
    @State private var found: [KanbanCard]?

    private var words: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var tasks: [KanbanCard] {
        let open = board.tasks.filter { !["done", KanbanBoard.archived].contains($0.status) || picked.contains($0.id) }
        return (words.isEmpty ? open : found ?? open.filter { $0.title.localizedCaseInsensitiveContains(words) })
            .filter { $0.id != excluding }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: LK.Spacing.sm) {
                    LKSearchField("Search every task", text: $query).padding(.bottom, 4)
                    ForEach(tasks) { task in
                        Button {
                            if picked.remove(task.id) == nil { picked.insert(task.id) }
                        } label: {
                            BoardTaskCard(task: task, agent: TaskAgent(task.assignee, on: gateway),
                                          statusLabel: KanbanBoard.label(task.status, in: board), query: words,
                                          chosen: picked.contains(task.id))
                                .lkSoftCard()
                        }
                        .buttonStyle(.lkPressable)
                    }
                    if tasks.isEmpty {
                        Text(words.isEmpty ? "No other open tasks." : "No tasks with “\(words)”.")
                            .foregroundStyle(.secondary).padding(.vertical, LK.Spacing.xl)
                    }
                }
                .padding(LK.Spacing.lg)
            }
            .scrollDismissesKeyboard(.immediately)
            .background(LK.Canvas.page.ignoresSafeArea())
            .navigationTitle("Waits On")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                        done(picked)
                    }
                }
            }
            .onAppear { picked = chosen }
            .task(id: words) {
                guard !words.isEmpty else { found = nil; return }
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
                found = try? await gateway.searchTasks(words, on: board.board).tasks
            }
        }
    }
}

/// A new board, or changing one: name, what it's for, an emoji and a colour.
struct BoardEditSheet: View {
    let gateway: GatewayClient
    /// nil: a new one.
    let board: KanbanBoardInfo?
    let saved: (KanbanBoardsResult) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var about = ""
    @State private var icon = ""
    @State private var color: String?
    @State private var busy = false
    @State private var confirmingArchive = false
    @State private var problem: String?
    @FocusState private var focused: Bool

    static let colors = ["#2994a3", "#ed8c4d", "#3d69a8", "#54946b", "#c75c54", "#d4a14a", "#735e9e", "#458cba"]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: LK.Spacing.lg) {
                    HStack(spacing: LK.Spacing.md) {
                        TextField("🏠", text: $icon)
                            .multilineTextAlignment(.center)
                            .font(.title2)
                            .frame(width: 52, height: 52)
                            .background((Color(boardHex: color) ?? LK.Palette.accent).opacity(0.18), in: Circle())
                            .onChange(of: icon) { _, new in if new.count > 1 { icon = String(new.suffix(1)) } }
                            .accessibilityLabel("Emoji")
                        TextField("Board name", text: $name).font(LK.Typography.title).focused($focused)
                    }
                    .lkSoftCard()
                    TextField("What it's for (optional)", text: $about, axis: .vertical).lineLimit(2...5).lkSoftCard()
                    LKFlow(spacing: 10, lineSpacing: 10) {
                        ForEach(Self.colors, id: \.self) { hex in
                            Button { color = color == hex ? nil : hex } label: {
                                Circle().fill(Color(boardHex: hex) ?? .gray).frame(width: 32, height: 32)
                                    .overlay { if color == hex { Image(systemName: "checkmark").font(.footnote.bold()).foregroundStyle(.white) } }
                                    .frame(width: 44, height: 44)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Colour \((Self.colors.firstIndex(of: hex) ?? 0) + 1)")
                            .accessibilityAddTraits(color == hex ? .isSelected : [])
                        }
                    }
                    .lkSoftCard()
                    if let board {
                        if !board.current {
                            LKSecondaryButton("Make It the Main Board", systemImage: "star") { run { try await gateway.useBoard(board.slug) } }
                            Text("Agents add tasks to the main board when nobody says which.")
                                .font(LK.Typography.footnote).foregroundStyle(.secondary)
                        }
                        if board.slug != "default" {
                            LKSecondaryButton("Archive Board…", systemImage: "archivebox", role: .destructive) { confirmingArchive = true }
                        }
                    }
                }
                .padding(LK.Spacing.lg)
            }
            .background(LK.Canvas.page.ignoresSafeArea())
            .lkBottomBar {
                if let problem { LKNotice(.warning, problem) }
                LKPrimaryButton(board == nil ? "Make Board" : "Save") { save() }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || busy)
            }
            .navigationTitle(board == nil ? "New Board" : "Edit Board")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .confirmationDialog("Archive this board?", isPresented: $confirmingArchive, titleVisibility: .visible) {
                Button("Archive Board", role: .destructive) {
                    if let board { run { try await gateway.archiveBoard(board.slug) } }
                }
            } message: {
                Text("It leaves Lekora with all its tasks. Hermes keeps it in its archive on the Hermes instance.")
            }
            .onAppear {
                if let board {
                    name = board.name
                    about = board.description ?? ""
                    icon = board.icon ?? ""
                    color = board.color?.lowercased()
                } else {
                    focused = true
                }
            }
        }
    }

    private func save() {
        run {
            if let board {
                return try await gateway.editBoard(board.slug, name: name, description: about, icon: icon, color: color)
            }
            return try await gateway.createBoard(name: name, description: about, icon: icon, color: color)
        }
    }

    private func run(_ action: @escaping () async throws -> KanbanBoardsResult) {
        busy = true
        problem = nil
        Task {
            defer { busy = false }
            do {
                let result = try await action()
                saved(result)
                dismiss()
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

extension Color {
    /// "#22c55e", as Hermes keeps a board's colour.
    init?(boardHex hex: String?) {
        guard let hex, hex.count == 7, hex.hasPrefix("#"), let value = Int(hex.dropFirst(), radix: 16) else { return nil }
        self.init(red: Double((value >> 16) & 255) / 255, green: Double((value >> 8) & 255) / 255, blue: Double(value & 255) / 255)
    }
}
