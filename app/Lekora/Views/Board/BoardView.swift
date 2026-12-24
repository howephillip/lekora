import SwiftUI

/// The board (docs/kanban.md): Hermes' kanban board on this instance, shared by every agent, in Home's
/// look. At the top, what needs you, what's being worked on, what's next and what's done; every task as a
/// card; search through all of them. Or side by side, as columns you drag cards between.
struct BoardView: View {
    enum Layout: String { case list, columns }
    enum Filter: Equatable { case lane(KanbanBoard.Lane), archived }

    @ObservedObject var gateway: GatewayClient
    @AppStorage("boardLayout") private var layoutChoice = Layout.list.rawValue
    @State private var board: KanbanBoardResult?
    @State private var boardSlug: String?
    @State private var failure: String?
    /// nil: everyone's; "": nobody's; else that agent's.
    @State private var assignee: String?
    @State private var filter: Filter?
    @State private var query = ""
    @State private var results: KanbanSearchResult?
    @State private var searching = false
    /// Finished (or archived) tasks past the ones the board sends, loaded as you ask for them.
    @State private var older: [KanbanCard] = []
    @State private var olderLeft = true
    @State private var loadingOlder = false
    /// Choosing several tasks (nil: not choosing).
    @State private var chosen: Set<String>?
    @State private var column: String?
    @State private var dropOn: String?

    @State private var creating = false
    @State private var answering: KanbanCard?
    @State private var assigning: [KanbanCard]?
    @State private var deleting: [KanbanCard]?
    @State private var editingBoard: KanbanBoardInfo?
    @State private var newBoard = false
    @State private var blocking: KanbanCard?
    @State private var reason = ""
    @State private var toast: BoardToast?
    @State private var changes = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    private var layout: Layout { Layout(rawValue: layoutChoice) ?? .list }
    private var connected: Bool {
        if case .connected = gateway.state { return true }
        return false
    }
    private var words: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var agentIds: Set<String> { Set(gateway.profiles.map(\.profile_id)) }
    private var tasks: [KanbanCard] { KanbanBoard.filtered(board?.tasks ?? [], assignee: assignee) }
    /// Everything on screen can come from the board, the search or the older pages.
    private var everything: [KanbanCard] {
        var seen: Set<String> = []
        return ((board?.tasks ?? []) + (results?.tasks ?? []) + older).filter { seen.insert($0.id).inserted }
    }

    var body: some View {
        sheets(content)
            .background(LK.Canvas.page.ignoresSafeArea())
            .navigationTitle(chosen.map { $0.isEmpty ? "Choose Tasks" : "\($0.count) Chosen" } ?? "Board")
            .navigationSubtitle(chosen == nil ? gateway.savedHost?.instanceName ?? "" : "")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { toolbar }
            .sensoryFeedback(.selection, trigger: filter)
            .sensoryFeedback(.success, trigger: changes)
            .task(id: "\(boardSlug ?? "")-\(connected)") { await load() }
            // Changed elsewhere (an agent, Hermes, another phone): a moment later, load again.
            .task(id: gateway.kanbanChanges) {
                guard board != nil, gateway.lastKanbanChange?.board == board?.board else { return }
                try? await Task.sleep(nanoseconds: 400_000_000)
                guard !Task.isCancelled else { return }
                await load()
            }
            .task(id: "\(words)|\(assignee ?? "*")|\(board?.board ?? "")") { await search() }
            .onChange(of: "\(assignee ?? "*")|\(boardSlug ?? "")|\(filter == .archived)") { _, _ in
                older = []
                olderLeft = true
                if filter == .archived { Task { await loadOlder() } }
            }
            .task(id: toast) {
                guard toast != nil else { return }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled else { return }
                withAnimation(LK.Motion.snap) { toast = nil }
            }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if chosen != nil {
            ToolbarItem(placement: .primaryAction) {
                Button("Done") { withAnimation(LK.Motion.snap) { chosen = nil } }
            }
        } else {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    withAnimation(LK.Motion.snap) { layoutChoice = (layout == .list ? Layout.columns : .list).rawValue }
                    filter = nil
                } label: {
                    Label(layout == .list ? "Show Columns" : "Show List",
                          systemImage: layout == .list ? "rectangle.split.3x1" : "rectangle.grid.1x2")
                }
                .disabled(board == nil)
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("Choose Several", systemImage: "checkmark.circle") { withAnimation(LK.Motion.snap) { chosen = [] } }
                    Button("Archived Tasks", systemImage: "archivebox") {
                        layoutChoice = Layout.list.rawValue
                        query = ""
                        filter = .archived
                    }
                    Section {
                        if let info { Button("Edit Board", systemImage: "slider.horizontal.3") { editingBoard = info } }
                        Button("New Board", systemImage: "plus.rectangle.on.rectangle") { newBoard = true }
                    }
                } label: {
                    Label("More", systemImage: "ellipsis")
                }
                .disabled(board == nil || !connected)
            }
        }
    }

    private var info: KanbanBoardInfo? { board?.boards.first { $0.slug == board?.board } }

    // MARK: - The page

    @ViewBuilder
    private var content: some View {
        if let board {
            ZStack(alignment: .bottomTrailing) {
                VStack(spacing: 0) {
                    // Above both layouts, so typing doesn't lose the keyboard when the columns give way to results.
                    LKSearchField("Search every task", text: $query)
                        .padding(.horizontal, LK.Spacing.lg)
                        .padding(.bottom, LK.Spacing.sm)
                    if layout == .columns && words.isEmpty {
                        columns(board)
                    } else {
                        list(board)
                    }
                }
                if chosen == nil {
                    LKComposeButton("New Task", symbol: "plus") { creating = true }
                        .disabled(!connected)
                        .padding(LK.Spacing.xl)
                }
            }
            .overlay(alignment: .bottom) {
                if let toast {
                    BoardToastView(toast: toast)
                        .padding(.bottom, chosen == nil ? 100 : 12)
                }
            }
            .safeAreaInset(edge: .bottom) { if chosen != nil { chosenBar(board) } }
        } else if !connected {
            ContentUnavailableView("Not Connected", systemImage: "wifi.slash",
                                   description: Text("The board is on \(gateway.savedHost?.instanceName ?? "your Hermes instance"). It shows when Lekora can reach it."))
        } else if let failure {
            ContentUnavailableView {
                Label("Couldn't Load the Board", systemImage: "exclamationmark.triangle")
            } description: {
                Text(failure)
            } actions: {
                Button("Try Again") { Task { await load() } }
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func list(_ board: KanbanBoardResult) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: LK.Spacing.md) {
                boards(board)
                if !words.isEmpty {
                    searchList(board)
                } else {
                    if filter == .archived {
                        archivedList(board)
                    } else {
                        tiles(board)
                        agents(board)
                        lanes(board)
                    }
                }
            }
            .padding(.horizontal, LK.Spacing.lg)
            .padding(.top, LK.Spacing.xs)
            .padding(.bottom, 96)  // room for the New Task button
            .animation(LK.Motion.respecting(reduceMotion, LK.Motion.appear), value: tasks.map { $0.id + $0.status })
            .animation(LK.Motion.respecting(reduceMotion, LK.Motion.appear), value: filter)
        }
        .scrollDismissesKeyboard(.immediately)
        .refreshable { await load() }
    }

    @ViewBuilder
    private func boards(_ board: KanbanBoardResult) -> some View {
        if board.boards.count > 1 {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: LK.Spacing.sm) {
                    ForEach(board.boards) { one in
                        BoardChip(icon: one.icon, symbol: "square.stack.3d.up.fill", tint: Color(boardHex: one.color) ?? LK.Palette.accent,
                                  title: one.name, count: one.open, selected: one.slug == board.board) {
                            guard one.slug != board.board else { return }
                            filter = nil
                            boardSlug = one.slug
                        }
                        .contextMenu { Button("Edit Board", systemImage: "slider.horizontal.3") { editingBoard = one } }
                    }
                }
                .padding(.horizontal, LK.Spacing.lg)
            }
            .padding(.horizontal, -LK.Spacing.lg)
        }
    }

    private func count(_ lane: KanbanBoard.Lane) -> Int {
        if lane == .done { return KanbanBoard.finishedToday(tasks) }
        return tasks.filter { KanbanBoard.lane($0, agents: agentIds) == lane }.count
    }

    private func tiles(_ board: KanbanBoardResult) -> some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: typeSize >= .xxxLarge ? 2 : 4)
        return LazyVGrid(columns: columns, spacing: 10) {
            ForEach(KanbanBoard.Lane.allCases) { lane in
                BoardLaneTile(lane: lane, count: count(lane), title: lane == .done ? "Done Today" : nil,
                              selected: filter == .lane(lane), dimmed: filter != nil && filter != .lane(lane)) {
                    filter = filter == .lane(lane) ? nil : .lane(lane)
                }
            }
        }
    }

    /// Agents with open tasks: tap one to see only theirs.
    @ViewBuilder
    private func agents(_ board: KanbanBoardResult) -> some View {
        let open = board.tasks.filter { $0.status != "done" && $0.status != KanbanBoard.archived }
        let by = Dictionary(grouping: open) { $0.assignee ?? "" }
        let ids = by.keys.filter { !$0.isEmpty }.sorted { (by[$0]?.count ?? 0, $1) > (by[$1]?.count ?? 0, $0) }
        if ids.count + (by[""] == nil ? 0 : 1) > 1 || assignee != nil {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(ids, id: \.self) { id in
                        person(id, open: by[id] ?? [])
                    }
                    if let nobody = by[""] { person("", open: nobody) }
                }
                .padding(.horizontal, LK.Spacing.lg)
                .padding(.vertical, 4)
            }
            .padding(.horizontal, -LK.Spacing.lg)
        }
    }

    private func person(_ id: String, open: [KanbanCard]) -> some View {
        let agent = TaskAgent(id, on: gateway)
        let picked = assignee == id
        let name = id.isEmpty ? "Nobody" : agent.name ?? id
        return Button {
            withAnimation(LK.Motion.snap) { assignee = picked ? nil : id }
        } label: {
            VStack(spacing: 5) {
                TaskAgentAvatar(agent: agent, size: 46, working: open.contains { $0.status == "running" })
                    .padding(5)
                    .overlay { Circle().strokeBorder(LK.Palette.accent, lineWidth: picked ? 2.5 : 0) }
                    .overlay(alignment: .topTrailing) {
                        Text("\(open.count)")
                            .font(LK.Typography.caption2Strong)
                            .monospacedDigit()
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(LK.Canvas.card, in: Capsule())
                            .overlay { Capsule().strokeBorder(LK.Canvas.page, lineWidth: 1.5) }
                            .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // bigger would cover the face
                    }
                Text(name)
                    .font(LK.Typography.caption.weight(picked ? .semibold : .regular))
                    .foregroundStyle(picked ? .primary : .secondary)
                    .lineLimit(1)
                    .frame(maxWidth: typeSize.isAccessibilitySize ? 180 : 72)
            }
            .opacity(assignee == nil || picked ? 1 : 0.45)
        }
        .buttonStyle(.lkPressable)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name), \(open.count) open")
        .accessibilityAddTraits(picked ? [.isButton, .isSelected] : .isButton)
        .accessibilityHint(picked ? "Shows everyone's" : "Shows only theirs")
    }

    // MARK: - Lanes

    private static let shown: [KanbanBoard.Lane: Int] = [.needsYou: 4, .working: 6, .next: 5, .done: 4]

    @ViewBuilder
    private func lanes(_ board: KanbanBoardResult) -> some View {
        let agents = agentIds
        if case .lane(let lane) = filter {
            lanePage(lane, KanbanBoard.tasks(in: lane, of: tasks, agents: agents), board)
        } else if tasks.allSatisfy({ $0.status == KanbanBoard.archived }) {
            empty(assignee == nil ? "No tasks yet" : "Nothing here", assignee == nil
                  ? "Tasks you or your agents add to Hermes' board show here. Tap + to add the first."
                  : "There are no tasks for \(assignee?.isEmpty == true ? "nobody" : KanbanBoard.agentName(assignee, among: gateway.profiles) ?? "this agent").")
        } else {
            ForEach(KanbanBoard.Lane.allCases) { lane in
                let mine = KanbanBoard.tasks(in: lane, of: tasks, agents: agents)
                if !mine.isEmpty {
                    let limit = Self.shown[lane] ?? 5
                    header(lane, total: lane == .done && assignee == nil ? board.counts?["done"] ?? mine.count : mine.count,
                           more: mine.count > limit)
                    ForEach(mine.prefix(limit)) { task in card(task, board) }
                    if mine.count > limit {
                        showAll(lane == .done ? "All finished tasks" : "Show all \(mine.count)") { filter = .lane(lane) }
                    }
                }
            }
        }
    }

    private func header(_ lane: KanbanBoard.Lane, total: Int, more: Bool) -> some View {
        Button { filter = .lane(lane) } label: {
            HStack(spacing: 6) {
                Text(lane.title).font(LK.Typography.title).foregroundStyle(.primary)
                Text("\(total)").font(LK.Typography.title).monospacedDigit().foregroundStyle(.tertiary)
                Spacer()
                if more { Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary) }
            }
            .padding(.leading, 4)
            .padding(.top, LK.Spacing.md)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .allowsHitTesting(more)  // (disabled would grey the heading)
        .accessibilityAddTraits(.isHeader)
    }

    private func showAll(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                Image(systemName: "chevron.right").font(LK.Typography.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .font(LK.Typography.subheadline.weight(.medium))
            .foregroundStyle(LK.Palette.accent)
            .padding(14)
            .background(LK.Canvas.card.opacity(0.6), in: RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous))
        }
        .buttonStyle(.lkPressable)
    }

    /// One lane, whole: grouped by status when it has several, finished ones by day with every older page.
    @ViewBuilder
    private func lanePage(_ lane: KanbanBoard.Lane, _ mine: [KanbanCard], _ board: KanbanBoardResult) -> some View {
        if mine.isEmpty && lane != .done {
            empty(lane == .needsYou ? "All clear" : "Nothing here",
                  lane == .needsYou ? "No task needs you right now." : lane == .working ? "No agent is on a task right now." : "Nothing is lined up.")
        } else if lane == .done {
            let known = Set(mine.map(\.id))
            let all = mine + older.filter { !known.contains($0.id) }
            ForEach(LKHomeFeed.sections(all, date: { KanbanBoard.date($0.completed_at ?? $0.created_at) })) { day in
                LKDayHeader(day.title)
                ForEach(day.items) { card($0, board) }
            }
            olderButton(left: all.count < (assignee == nil ? board.counts?["done"] ?? 0 : .max))
        } else {
            let statuses = mine.map(\.status).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            ForEach(statuses, id: \.self) { status in
                let group = mine.filter { $0.status == status }
                LKDayHeader(groupTitle(status, board, group.count))
                ForEach(group) { card($0, board) }
            }
        }
    }

    private func groupTitle(_ status: String, _ board: KanbanBoardResult, _ count: Int) -> String {
        let title = status == "blocked" ? "Waiting for Your Answer" : status == "triage" ? "To Sort Out"
            : status == "review" ? "To Review" : KanbanBoard.label(status, in: board)
        return "\(title) · \(count)"
    }

    @ViewBuilder
    private func archivedList(_ board: KanbanBoardResult) -> some View {
        BoardHeadRow {
            HStack {
                Text("Archived").font(LK.Typography.title)
                Text("\(board.counts?[KanbanBoard.archived] ?? older.count)").font(LK.Typography.title).foregroundStyle(.tertiary)
            }
        } button: {
            LKPillButton("Close", systemImage: "xmark") { filter = nil }
        }
        .padding(.leading, 4)
        if older.isEmpty && !loadingOlder && !olderLeft {
            empty("Nothing archived", "Tasks you archive rest here, out of the way.")
        }
        ForEach(older) { card($0, board) }
        olderButton(left: true)
    }

    @ViewBuilder
    private func olderButton(left: Bool) -> some View {
        if loadingOlder {
            ProgressView().frame(maxWidth: .infinity).padding()
        } else if olderLeft && left {
            showAll("Show older") { Task { await loadOlder() } }
        }
    }

    private func loadOlder() async {
        guard !loadingOlder else { return }
        loadingOlder = true
        defer { loadingOlder = false }
        let status = filter == .archived ? KanbanBoard.archived : "done"
        let skip = older.count + (status == "done" ? tasks.filter { $0.status == "done" }.count : 0)
        do {
            let page = try await gateway.searchTasks("", on: board?.board, status: status, assignee: assigneeQuery, offset: skip)
            let have = Set(older.map(\.id))
            older += page.tasks.filter { !have.contains($0.id) }
            olderLeft = page.more
        } catch {
            olderLeft = false
            say(plain(error))
        }
    }

    /// For the search: everyone's (nothing said), nobody's (null), or one agent's.
    private var assigneeQuery: String?? {
        guard let assignee else { return nil }
        let id: String? = assignee.isEmpty ? nil : assignee
        return .some(id)
    }

    @ViewBuilder
    private func searchList(_ board: KanbanBoardResult) -> some View {
        if let results {
            let open = results.tasks.filter { $0.status != "done" }, finished = results.tasks.filter { $0.status == "done" }
            if results.tasks.isEmpty {
                empty("No tasks with “\(words)”", "Lekora looks in titles, descriptions, results and comments.")
            }
            if !open.isEmpty {
                LKDayHeader("Open · \(open.count)")
                ForEach(open) { card($0, board, query: words) }
            }
            if !finished.isEmpty {
                LKDayHeader("Finished · \(finished.count)\(results.more ? "+" : "")")
                ForEach(finished) { card($0, board, query: words) }
            }
            if results.more {
                showAll("Show more") { Task { await searchMore() } }
            }
        } else {
            ProgressView().frame(maxWidth: .infinity).padding(LK.Spacing.xl)
        }
    }

    private func search() async {
        guard !words.isEmpty, let board else { results = nil; return }
        if results != nil || !searching { try? await Task.sleep(nanoseconds: 300_000_000) }  // a moment after typing stops
        guard !Task.isCancelled else { return }
        let text = words
        do {
            let got = try await gateway.searchTasks(text, on: board.board, assignee: assigneeQuery)
            if !Task.isCancelled { results = got }
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            // An older plugin can't search: look through what's here.
            let here = tasks.filter { t in LKModelText.matches(text, in: [t.title, t.summary]) }
            results = KanbanSearchResult(board: board.board, tasks: here, more: false)
        }
    }

    private func searchMore() async {
        guard let now = results, let board else { return }
        do {
            let page = try await gateway.searchTasks(words, on: board.board, assignee: assigneeQuery, offset: now.tasks.count)
            results = KanbanSearchResult(board: now.board, tasks: now.tasks + page.tasks, more: page.more)
        } catch {
            say(plain(error))
        }
    }

    private func empty(_ title: String, _ words: String) -> some View {
        VStack(spacing: LK.Spacing.sm) {
            Image(systemName: "checkmark.seal").font(.largeTitle).foregroundStyle(LK.Palette.accent)
            Text(title).font(LK.Typography.headline)
            Text(words).font(LK.Typography.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, LK.Spacing.xxl)
    }

    // MARK: - Cards

    private func card(_ task: KanbanCard, _ board: KanbanBoardResult, query: String = "", inColumn: Bool = false) -> some View {
        let late = KanbanBoard.isOverdue(task)
        let body = BoardTaskCard(task: task, agent: TaskAgent(task.assignee, on: gateway),
                                 statusLabel: KanbanBoard.label(task.status, in: board), query: query,
                                 chosen: chosen.map { $0.contains(task.id) }, inColumn: inColumn)
        return VStack(alignment: .leading, spacing: 4) {
            if chosen != nil {
                Button {
                    if chosen?.remove(task.id) == nil { chosen?.insert(task.id) }
                } label: { body.contentShape(Rectangle()) }
                    .buttonStyle(.lkPressable)
            } else {
                NavigationLink {
                    TaskDetailView(gateway: gateway, boardSlug: board.board, taskId: task.id, board: board)
                } label: { body.contentShape(Rectangle()) }
                    .buttonStyle(.lkPressable)
                    .simultaneousGesture(TapGesture().onEnded { LKKeyboard.dismiss() })
                next(task, board, inColumn: inColumn)
            }
        }
        .lkSoftCard(padding: inColumn ? 12 : 14, tint: late ? LK.Palette.danger : nil)
        .contextMenu { if chosen == nil { quickActions(task, board) } }
        .transition(.opacity.combined(with: .scale(scale: 0.96)))
    }

    /// The one or two things you'd do next, right on the card.
    @ViewBuilder
    private func next(_ task: KanbanCard, _ board: KanbanBoardResult, inColumn: Bool) -> some View {
        let allowed = KanbanBoard.moves(for: task, in: board)
        let indent: CGFloat = inColumn || typeSize.isAccessibilitySize ? 0 : 52
        Group {
            switch task.status {
            case "blocked" where allowed.contains("ready"):
                LKPillButton("Answer", systemImage: "arrowshape.turn.up.left.fill", filled: true) { answering = task }
            case "review":
                TaskFlow(spacing: 8, lineSpacing: 2) {
                    if allowed.contains("done") {
                        LKPillButton("Approve", systemImage: "checkmark", filled: true) { move(task, to: "done", board) }
                    }
                    if allowed.contains("ready") { LKPillButton("Send Back") { answering = task } }
                }
            case "triage" where allowed.contains("ready"):
                if TaskAgent(task.assignee, on: gateway).known {
                    LKPillButton("Start", systemImage: "play.fill") { move(task, to: "ready", board) }
                } else {
                    LKPillButton("Choose Agent", systemImage: "person.fill") { assigning = [task] }
                }
            default:
                EmptyView()
            }
        }
        .padding(.leading, indent)
    }

    // Flat: choices in a submenu didn't always run (seen in the simulator).
    @ViewBuilder
    private func quickActions(_ task: KanbanCard, _ board: KanbanBoardResult) -> some View {
        if ["blocked", "review"].contains(task.status) {
            Button(task.status == "review" ? "Send Back" : "Answer", systemImage: "arrowshape.turn.up.left") { answering = task }
        }
        if task.status != KanbanBoard.archived {
            Button("Assign To…", systemImage: "person") { assigning = [task] }
        }
        Section {
            ForEach(KanbanBoard.moves(for: task, in: board), id: \.self) { status in
                Button(KanbanBoard.moveTitle(status, from: task.status, in: board), systemImage: KanbanBoard.symbol(status)) {
                    if status == "blocked" { blocking = task } else { move(task, to: status, board) }
                }
            }
        }
        if task.status != "running" {
            Section { Button("Delete…", systemImage: "trash", role: .destructive) { deleting = [task] } }
        }
    }

    // MARK: - Columns

    private func columns(_ board: KanbanBoardResult) -> some View {
        let sections = KanbanBoard.sections(board, assignee: assignee, includeEmpty: true)
        return VStack(spacing: LK.Spacing.sm) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: LK.Spacing.sm) {
                    if let assignee {
                        BoardChip(symbol: "xmark", title: assignee.isEmpty ? "Nobody" : KanbanBoard.agentName(assignee, among: gateway.profiles) ?? assignee,
                                  selected: true) { self.assignee = nil }
                    }
                    ForEach(sections) { section in
                        BoardChip(symbol: KanbanBoard.symbol(section.key), tint: KanbanBoard.tint(section.key), title: section.label,
                                  count: total(section, board), selected: (column ?? sections.first?.key) == section.key) {
                            withAnimation(LK.Motion.respecting(reduceMotion, LK.Motion.panel)) { column = section.key }
                        }
                    }
                }
                .padding(.horizontal, LK.Spacing.lg)
            }
            .fixedSize(horizontal: false, vertical: true)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: LK.Spacing.md) {
                    ForEach(sections) { section in
                        columnView(section, board)
                            .containerRelativeFrame(.horizontal) { width, _ in min(width * 0.84, 360) }
                            .id(section.key)
                    }
                }
                .scrollTargetLayout()
            }
            .contentMargins(.horizontal, LK.Spacing.lg, for: .scrollContent)
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition(id: $column, anchor: .leading)
        }
        .onAppear {
            // Opens on the first column with something in it.
            if column == nil { column = sections.first { !$0.tasks.isEmpty }?.key }
        }
    }

    private func total(_ section: KanbanBoard.Section, _ board: KanbanBoardResult) -> Int {
        assignee == nil ? board.counts?[section.key] ?? section.tasks.count : section.tasks.count
    }

    private func columnView(_ section: KanbanBoard.Section, _ board: KanbanBoardResult) -> some View {
        let tint = KanbanBoard.tint(section.key)
        let over = dropOn == section.key
        return VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            HStack(spacing: 8) {
                Image(systemName: KanbanBoard.symbol(section.key)).foregroundStyle(tint)
                Text(section.label).font(LK.Typography.headline)
                Spacer()
                Text("\(total(section, board))").font(LK.Typography.headline).monospacedDigit().foregroundStyle(.secondary)
            }
            .padding(.horizontal, 6)
            .padding(.top, 4)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            ScrollView(showsIndicators: false) {
                LazyVStack(spacing: 10) {
                    ForEach(section.tasks) { task in
                        card(task, board, inColumn: true)
                            .draggable(task.id) {
                                Text(task.title).font(LK.Typography.headline).lineLimit(2).frame(width: 240, alignment: .leading).lkSoftCard()
                            }
                    }
                    if section.tasks.isEmpty {
                        Text(section.key == "running" ? "Nothing running" : "Drop a task here")
                            .font(LK.Typography.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 90)
                            .overlay {
                                RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous)
                                    .strokeBorder(.quaternary, style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                            }
                    }
                }
                .padding(.vertical, 4)
                .padding(.horizontal, 2)
                .padding(.bottom, 96)
            }
        }
        .padding(8)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(tint.opacity(over ? 0.22 : 0.07), in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 28, style: .continuous).strokeBorder(tint, lineWidth: over ? 2 : 0) }
        .animation(LK.Motion.snap, value: over)
        .dropDestination(for: String.self) { ids, _ in
            guard let task = board.tasks.first(where: { ids.contains($0.id) }), task.status != section.key else { return false }
            guard KanbanBoard.moves(for: task, in: board).contains(section.key) else {
                say(section.key == "running" ? "Hermes starts tasks itself: drop it on Ready and an agent picks it up."
                    : "Hermes doesn't move a \(KanbanBoard.label(task.status, in: board).lowercased()) task to \(section.label).")
                return false
            }
            move(task, to: section.key, board)
            return true
        } isTargeted: { targeted in
            if targeted { dropOn = section.key } else if dropOn == section.key { dropOn = nil }
        }
    }

    // MARK: - Several at once

    private func chosenBar(_ board: KanbanBoardResult) -> some View {
        let picked = everything.filter { chosen?.contains($0.id) == true }
        let moves = KanbanBoard.sharedMoves(for: picked, in: board)
        // With larger text: only words, then side by side to scroll.
        return ViewThatFits(in: .horizontal) {
            chosenActions(picked, moves, board, icons: true)
            chosenActions(picked, moves, board, icons: false)
            ScrollView(.horizontal, showsIndicators: false) { chosenActions(picked, moves, board, icons: false) }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)  // so Delete stays in sight
        .padding(.horizontal, LK.Spacing.lg)
        .padding(.vertical, LK.Spacing.xs)
        .glassEffect(LK.Glass.bar, in: Capsule())
        .padding(.horizontal, LK.Spacing.lg)
    }

    private func chosenActions(_ picked: [KanbanCard], _ moves: [String], _ board: KanbanBoardResult, icons: Bool) -> some View {
        HStack(spacing: LK.Spacing.sm) {
            Menu {
                ForEach(moves, id: \.self) { status in
                    Button(KanbanBoard.moveTitle(status, from: picked.first?.status ?? "", in: board), systemImage: KanbanBoard.symbol(status)) {
                        many(picked, "Moved to \(KanbanBoard.label(status, in: board))") { try await gateway.moveTasks($0, on: board.board, to: status) }
                    }
                }
            } label: { LKPillLabel("Move", systemImage: icons ? "arrow.right" : nil, filled: true) }
                .disabled(moves.isEmpty)
            LKPillButton("Assign", systemImage: icons ? "person.fill" : nil) { assigning = picked }.disabled(picked.isEmpty)
            Spacer(minLength: 0)
            LKPillButton("Delete", systemImage: icons ? "trash" : nil, tint: LK.Palette.danger) { deleting = picked }.disabled(picked.isEmpty)
        }
    }

    private func many(_ tasks: [KanbanCard], _ done: String, _ change: @escaping ([String]) async throws -> KanbanBulkResult) {
        Task {
            do {
                let results = try await change(tasks.map(\.id)).results
                let failed = results.filter { !$0.ok }
                if failed.isEmpty {
                    changes += 1
                    chosen = nil
                    say("\(done): \(results.count) task\(results.count == 1 ? "" : "s")")
                } else {
                    // The ones that didn't stay chosen, with why.
                    if chosen != nil { chosen = Set(failed.map(\.task_id)) }
                    say("\(results.count - failed.count) done, \(failed.count) not: \(failed.first?.reason ?? "Hermes said no")")
                }
            } catch {
                say(plain(error))
            }
            await load()
        }
    }

    // MARK: - Changes

    private func move(_ task: KanbanCard, to status: String, _ board: KanbanBoardResult, note: String? = nil) {
        change(task) {
            try await gateway.moveTask(task.id, on: board.board, to: status, note: note)
        } then: { now in
            let label = now.status == KanbanBoard.archived ? "Archived" : "Moved to \(KanbanBoard.label(now.status, in: board))"
            // A way back only where Hermes allows it.
            guard board.moves[now.status]?.contains(task.status) == true, task.status != "running" else { return say(label) }
            say(label) { move(now, to: task.status, board) }
        }
    }

    private func change(_ task: KanbanCard, _ action: @escaping () async throws -> KanbanCard, then: @escaping (KanbanCard) -> Void) {
        Task {
            do {
                let now = try await action()
                changes += 1
                put(now)
                then(now)
            } catch {
                say(plain(error))
            }
            await load()
        }
    }

    /// Shows a change straight away, before the board loads again.
    private func put(_ card: KanbanCard) {
        if let index = board?.tasks.firstIndex(where: { $0.id == card.id }) { board?.tasks[index] = card }
        if let now = results, let index = now.tasks.firstIndex(where: { $0.id == card.id }) {
            var tasks = now.tasks
            tasks[index] = card
            results = KanbanSearchResult(board: now.board, tasks: tasks, more: now.more)
        }
        older.removeAll { $0.id == card.id && card.status != (filter == .archived ? KanbanBoard.archived : "done") }
    }

    private func say(_ text: String, undo: (() -> Void)? = nil) {
        withAnimation(LK.Motion.respecting(reduceMotion, LK.Motion.snap)) {
            toast = BoardToast(text: text, undo: undo.map { action in { toast = nil; action() } })
        }
    }

    /// Something this plugin version doesn't know yet reads as that.
    private func plain(_ error: Error) -> String {
        if (error as? HostError)?.code == "INVALID_MESSAGE" { return "Update the Lekora plugin on your Hermes instance to do that." }
        return error.localizedDescription
    }

    private func load() async {
        guard connected else { return }
        do {
            let got = try await gateway.kanbanBoard(boardSlug)
            board = got
            failure = nil
            // Its archive went away (or never was): back to a board that's there.
            if boardSlug == nil { boardSlug = got.board }
        } catch let error as HostError where error.code == "UNKNOWN_BOARD" && boardSlug != nil {
            boardSlug = nil
        } catch is CancellationError {
        } catch {
            if board == nil { failure = error.localizedDescription }
        }
    }

    // MARK: - Sheets

    private func sheets<V: View>(_ content: V) -> some View {
        content
            .sheet(isPresented: $creating) {
                if let board {
                    TaskEditorView(gateway: gateway, board: board, task: nil, startsFor: assignee) { card in
                        say("Added to \(KanbanBoard.label(card.status, in: board))")
                        changes += 1
                        Task { await load() }
                    }
                }
            }
            .sheet(item: $answering) { task in
                if let board {
                    TaskAnswerSheet(gateway: gateway, board: board.board, task: task) { card in
                        put(card)
                        changes += 1
                        say("Sent. The task goes on.")
                        Task { await load() }
                    }
                }
            }
            .sheet(isPresented: Binding(get: { assigning != nil }, set: { if !$0 { assigning = nil } })) {
                let picked = assigning ?? []
                TaskAgentSheet(gateway: gateway, current: picked.count == 1 ? picked[0].assignee : "?") { agent in
                    assign(picked, to: agent)
                }
            }
            .sheet(item: $editingBoard) { info in
                BoardEditSheet(gateway: gateway, board: info) { result in
                    if result.boards.contains(where: { $0.slug == boardSlug }) { Task { await load() } } else { boardSlug = nil }
                }
            }
            .sheet(isPresented: $newBoard) {
                BoardEditSheet(gateway: gateway, board: nil) { boardSlug = $0.board }
            }
            .confirmationDialog(deleting?.count == 1 ? "Delete this task?" : "Delete \(deleting?.count ?? 0) tasks?",
                                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                                titleVisibility: .visible, presenting: deleting) { tasks in
                Button("Delete", role: .destructive) {
                    many(tasks, "Deleted") { try await gateway.deleteTasks($0, on: board?.board) }
                }
            } message: { tasks in
                Text("\(tasks.count == 1 ? "“\(tasks[0].title)” and its comments leave" : "They leave") the board for good. Archive keeps them out of the way instead.")
            }
            .alert("Why Is It Blocked?", isPresented: Binding(get: { blocking != nil }, set: { if !$0 { blocking = nil } }),
                   presenting: blocking) { task in
                TextField("A reason (optional)", text: $reason)
                Button("Cancel", role: .cancel) { reason = "" }
                Button("Block") {
                    let words = reason.trimmingCharacters(in: .whitespacesAndNewlines)
                    reason = ""
                    if let board { move(task, to: "blocked", board, note: words.isEmpty ? nil : words) }
                }
            } message: { _ in
                Text("It waits here until you answer it or move it on.")
            }
    }

    private func assign(_ tasks: [KanbanCard], to agent: String?) {
        guard let board else { return }
        let name = KanbanBoard.agentName(agent, among: gateway.profiles) ?? "Nobody"
        if tasks.count == 1, let task = tasks.first {
            guard task.assignee != agent else { return }
            change(task) {
                try await gateway.assignTask(task.id, on: board.board, to: agent, stopFirst: task.status == "running")
            } then: { _ in say(task.status == "running" ? "Stopped, and now for \(name)" : "Now for \(name)") }
        } else if !tasks.isEmpty {
            many(tasks, "Now for \(name)") { try await gateway.assignTasks($0, on: board.board, to: agent, stopFirst: true) }
        }
    }
}
