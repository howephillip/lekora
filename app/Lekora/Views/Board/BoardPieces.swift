import SwiftUI

// The Board's pieces (docs/kanban.md), in Home's look: task cards, the tiles at the top, small facts,
// and the sheets for answering, picking an agent and picking tasks.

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

/// The status in its colour ("Blocked").
struct TaskStatusPill: View {
    let status: String
    let label: String

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: KanbanBoard.symbol(status)).imageScale(.small).foregroundStyle(KanbanBoard.tint(status))
            Text(label).foregroundStyle(.primary.opacity(0.8))
        }
        .font(LK.Typography.caption2Strong)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(KanbanBoard.tint(status).opacity(0.14), in: Capsule())
        .fixedSize()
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
        TaskFlow(spacing: 8, lineSpacing: 5) {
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

/// Small things side by side that go to the next line when there's no room.
struct TaskFlow: SwiftUI.Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 6

    /// The width we get back when placing is the one we asked for, rounded to the screen's pixels. Without this
    /// slack the last item went to a second line that the card had no room for ("Add Files" over the next card).
    static let slack: CGFloat = 1

    /// Which items go on which line.
    static func lines(_ widths: [CGFloat], in width: CGFloat, spacing: CGFloat) -> [[Int]] {
        var lines: [[Int]] = []
        var x: CGFloat = 0
        for (index, item) in widths.enumerated() {
            if lines.isEmpty || x + item > width + slack {
                lines.append([])
                x = 0
            }
            lines[lines.count - 1].append(index)
            x += item + spacing
        }
        return lines
    }

    private func rows(_ width: CGFloat, _ subviews: Subviews) -> [(items: [(index: Int, size: CGSize)], height: CGFloat)] {
        let sizes = subviews.map { view in
            let size = view.sizeThatFits(.unspecified)
            return size.width > width + Self.slack ? view.sizeThatFits(ProposedViewSize(width: width, height: nil)) : size
        }
        return Self.lines(sizes.map(\.width), in: width, spacing: spacing).map { line in
            (items: line.map { ($0, sizes[$0]) }, height: line.map { sizes[$0].height }.max() ?? 0)
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = rows(proposal.width ?? .infinity, subviews)
        let width = rows.map { $0.items.reduce(0) { $0 + $1.size.width } + spacing * CGFloat(max($0.items.count - 1, 0)) }.max() ?? 0
        return CGSize(width: width, height: rows.reduce(0) { $0 + $1.height } + lineSpacing * CGFloat(max(rows.count - 1, 0)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(bounds.width, subviews) {
            var x = bounds.minX
            for item in row.items {
                subviews[item.index].place(at: CGPoint(x: x, y: y + (row.height - item.size.height) / 2), proposal: ProposedViewSize(item.size))
                x += item.size.width + spacing
            }
            y += row.height + lineSpacing
        }
    }
}

/// A heading with its button at the end, or under it when they don't fit side by side.
struct BoardHeadRow<Heading: View, Action: View>: View {
    @ViewBuilder let heading: Heading
    @ViewBuilder let button: Action

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack { heading; Spacer(); button }
            VStack(alignment: .leading, spacing: LK.Spacing.xs) { heading; button }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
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
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 2) {
                Image(systemName: lane.symbol)
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(lane.tint)
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // stays inside its circle
                    .frame(width: 28, height: 28)
                    .background(lane.tint.opacity(0.16), in: Circle())
                Text("\(count)")
                    .font(.system(.title, design: .rounded).weight(.bold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .contentTransition(.numericText())
                    .foregroundStyle(count == 0 ? .secondary : .primary)
                Text(title ?? lane.title)
                    .font(LK.Typography.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            .lkSoftCard(padding: 12, tint: selected ? lane.tint : nil)
            .overlay {
                RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous)
                    .strokeBorder(lane.tint, lineWidth: selected ? 2 : 0)
            }
            .opacity(dimmed ? 0.6 : 1)
        }
        .buttonStyle(.lkPressable)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title ?? lane.title), \(count)")
        .accessibilityHint(selected ? "Shows everything" : "Shows only these")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

/// A capsule to choose with (a board, a status).
struct BoardChip: View {
    var icon: String?
    var symbol: String?
    var tint: Color = LK.Palette.accent
    let title: String
    var count: Int?
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let icon, !icon.isEmpty {
                    Text(icon)
                } else if let symbol {
                    Image(systemName: symbol).imageScale(.small).foregroundStyle(tint)
                }
                Text(title).fontWeight(.semibold).lineLimit(1)
                if let count {
                    Text("\(count)").monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .font(LK.Typography.subheadline)
            .foregroundStyle(.primary)
            .padding(.horizontal, 14)
            .frame(minHeight: 38)
            .background { Capsule().fill(selected ? AnyShapeStyle(tint.opacity(0.2)) : AnyShapeStyle(LK.Canvas.card)) }
            .overlay { Capsule().strokeBorder(tint, lineWidth: selected ? 1.5 : 0) }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.lkPressable)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// What just happened, for a few seconds, with Undo when there's a way back.
struct BoardToast: Equatable {
    var id = UUID()
    var text: String
    var undo: (() -> Void)?
    static func == (a: BoardToast, b: BoardToast) -> Bool { a.id == b.id }
}

struct BoardToastView: View {
    let toast: BoardToast

    var body: some View {
        HStack(spacing: LK.Spacing.md) {
            Text(toast.text).font(LK.Typography.subheadline.weight(.medium)).lineLimit(3)
            if let undo = toast.undo {
                Button(action: undo) {
                    Text("Undo").font(LK.Typography.subheadline.weight(.bold)).foregroundStyle(LK.Palette.accent)
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .padding(.vertical, -13)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 13)
        // Solid enough to read over cards.
        .background(LK.Canvas.card.opacity(0.92), in: Capsule())
        .overlay { Capsule().strokeBorder(.quaternary, lineWidth: 0.5) }
        .shadow(color: .black.opacity(0.18), radius: 14, y: 5)
        .padding(.horizontal, LK.Spacing.lg)
        .transition(.move(edge: .bottom).combined(with: .opacity))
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
                    if let needs = task.needs, !needs.isEmpty {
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
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .onAppear { focused = true }
        .interactiveDismissDisabled(!clean.isEmpty)
    }

    private func send() {
        sending = true
        problem = nil
        Task {
            defer { sending = false }
            do {
                let card = try await gateway.answerTask(task.id, on: board, clean)
                answered(card)
                dismiss()
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

/// Picking an agent for a task: one tap.
struct TaskAgentSheet: View {
    @ObservedObject var gateway: GatewayClient
    var title = "Who's It For?"
    let current: String?
    let pick: (String?) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: LK.Spacing.sm) {
                    ForEach(gateway.profiles) { agent in
                        Button {
                            dismiss()
                            pick(agent.profile_id)
                        } label: {
                            HStack {
                                LKAgentPickRow(.init(id: agent.profile_id, palette: gateway.avatarPalettes[agent.profile_id],
                                                     name: agent.name, detail: agent.description))
                                if agent.profile_id == current { check }
                            }
                            .lkSoftCard(padding: 10)
                        }
                        .buttonStyle(.lkPressable)
                    }
                    Button {
                        dismiss()
                        pick(nil)
                    } label: {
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
                    TaskFlow(spacing: 10, lineSpacing: 10) {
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
                    if let problem { LKNotice(.warning, problem) }
                    LKPrimaryButton(board == nil ? "Make Board" : "Save") { save() }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || busy)
                    if let board {
                        if !board.current {
                            LKSecondaryButton("Make It the Main Board", systemImage: "star") { run { try await gateway.useBoard(board.slug) } }
                            Text("Agents add tasks to the main board when nobody says which.")
                                .font(LK.Typography.footnote).foregroundStyle(.secondary)
                        }
                        if board.slug != "default" {
                            LKSecondaryButton("Archive Board", systemImage: "archivebox", role: .destructive) { confirmingArchive = true }
                        }
                    }
                }
                .padding(LK.Spacing.lg)
            }
            .background(LK.Canvas.page.ignoresSafeArea())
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
