import PhotosUI
import SwiftUI

/// The words of a task you're editing: what they were when you opened them, and what changed on each side.
struct TaskWordsEdit: Equatable {
    var title: String
    var body: String

    init(title: String, body: String) {
        self.title = title.split(whereSeparator: \.isWhitespace).joined(separator: " ")  // on one line, as the board keeps it
        self.body = body.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    init(_ task: KanbanCard) { self.init(title: task.title, body: task.body ?? "") }

    /// Only what you changed: the rest stays as it is on the board, whoever wrote it.
    func edit(from opened: TaskWordsEdit) -> KanbanEdit {
        KanbanEdit(title: title == opened.title ? nil : title, body: body == opened.body ? nil : body)
    }

    /// What you changed that's different on the board now too.
    func clashes(opened: TaskWordsEdit, now: TaskWordsEdit) -> [EditClash] {
        [("title", "Title", \TaskWordsEdit.title), ("body", "Description", \TaskWordsEdit.body)].compactMap { id, name, field in
            let mine = self[keyPath: field], newer = now[keyPath: field]
            guard mine != opened[keyPath: field], newer != opened[keyPath: field], newer != mine else { return nil }
            return EditClash(id: id, title: name, mine: mine, newer: newer)
        }
    }

    /// What you opened, brought up to what your own last save (`sent`) changed on the board: its reply may have
    /// been lost, and it isn't someone else's change. Words you hadn't touched stay as you opened them, so a
    /// newer version of those is left alone.
    func after(_ sent: TaskWordsEdit?, now: TaskWordsEdit) -> TaskWordsEdit {
        guard let sent else { return self }
        return TaskWordsEdit(title: sent.title != title && now.title == sent.title ? now.title : title,
                             body: sent.body != body && now.body == sent.body ? now.body : body)
    }

    /// Yours on top of what's on the board now, except where the newer one stays.
    func onto(_ now: TaskWordsEdit, opened: TaskWordsEdit, newer: Set<String>) -> TaskWordsEdit {
        TaskWordsEdit(title: title == opened.title || newer.contains("title") ? now.title : title,
                      body: body == opened.body || newer.contains("body") ? now.body : body)
    }
}

/// A new task (docs/kanban.md): what needs doing and who for, with everything else one tap away. Or, for
/// a task that's there, its title and description (the rest is changed on its own page).
struct TaskEditorView: View {
    @ObservedObject var gateway: GatewayClient
    let board: KanbanBoardResult
    /// nil: a new task.
    let task: KanbanCard?
    /// A new one starts for this agent.
    var startsFor: String?
    let saved: (KanbanCard) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var title = ""
    @State private var details = ""
    /// Editing: the words as they were when you opened them (the page behind may load newer ones meanwhile).
    @State private var opened: TaskWordsEdit?
    /// Editing: your words as they were last sent, while the reply hasn't come.
    @State private var sent: TaskWordsEdit?
    /// Changed on the board too, since: which to keep?
    @State private var clash: Clash?
    @State private var assignee: String?
    @State private var priority = 0
    @State private var due: Date?
    @State private var pickingDay = false
    @State private var more = false
    @State private var waitsOn: Set<String> = []
    @State private var triage = false
    @State private var goal = false
    @State private var minutes: Int?
    @State private var model: TaskModelChoice?
    @State private var effort: String?
    @State private var skills: Set<String> = []
    @State private var files: [LKPendingAttachment] = []
    @State private var photos: [PhotosPickerItem] = []
    @State private var choosingPhotos = false
    @State private var choosingFiles = false
    /// Photos still being fetched (from iCloud, or long videos).
    @State private var fetching = 0
    @State private var choosingWaits = false
    @State private var choosingModel = false
    @State private var choosingSkills = false
    @State private var saving: String?
    @State private var problem: String?
    /// Added, though a file didn't make it: trying again only sends the files.
    @State private var made: KanbanCard?
    /// One id for this form, however often it's tried.
    @StateObject private var adding = OneAdd()
    /// The board as it was before the first try.
    @State private var before: [KanbanCard] = []
    /// A file whose reply was lost: it may be on the task.
    @State private var unsureFile: UUID?
    @FocusState private var titleFocused: Bool
    @FocusState private var detailsFocused: Bool

    private var isNew: Bool { task == nil }
    private var cleanTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool { !cleanTitle.isEmpty && saving == nil && fetching == 0 }
    /// It's on the board, or may be: what was sent stays as it is until that's settled.
    private var settled: Bool { made != nil || adding.unsure }
    private var words: TaskWordsEdit { TaskWordsEdit(title: title, body: details) }

    private struct Clash: Identifiable {
        let now: TaskWordsEdit
        let clashes: [EditClash]
        let id = UUID()
    }

    /// Something was typed or chosen that Cancel would lose.
    private var changed: Bool {
        if let opened { return words != opened }
        guard isNew else { return false }
        let typed: Bool = !words.title.isEmpty || !words.body.isEmpty || !files.isEmpty
        let chose: Bool = assignee != starting || priority != 0 || due != nil || !waitsOn.isEmpty
        let more: Bool = triage || goal || minutes != nil || model != nil || effort != nil
        return typed || chose || more
    }
    private var starting: String? { startsFor.flatMap { id in gateway.profiles.contains { $0.profile_id == id } ? id : nil } }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: LK.Spacing.lg) {
                    VStack(alignment: .leading, spacing: LK.Spacing.md) {
                        TextField(isNew ? "What needs doing?" : "Title", text: $title, axis: .vertical)
                            .font(LK.Typography.title)
                            .focused($titleFocused)
                        Divider()
                        TextField("Details: what to do, what done looks like", text: $details, axis: .vertical)
                            .lineLimit(3...14)
                            .focused($detailsFocused)
                    }
                    .lkSoftCard(padding: 16)
                    .disabled(settled)
                    if isNew {
                        Group {
                            who
                            when
                            importance
                        }
                        .disabled(settled)
                        attachments
                        moreOptions.disabled(settled)
                    }
                }
                .padding(LK.Spacing.lg)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(LK.Canvas.page.ignoresSafeArea())
            // Always in reach, above the keyboard too.
            .lkBottomBar {
                if let problem { LKNotice(.warning, problem) }
                LKPrimaryButton(saving ?? (adding.unsure ? "Check and Add" : isNew ? "Add Task" : "Save")) { save() }.disabled(!canSave)
            }
            .navigationTitle(isNew ? "New Task" : "Edit Task")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { FormCancelButton(changed: changed) { dismiss() }.disabled(saving != nil) }
            }
            .sheet(isPresented: $choosingWaits) {
                TaskPickSheet(gateway: gateway, board: board, chosen: waitsOn) { waitsOn = $0 }
            }
            .sheet(isPresented: $choosingModel) {
                TaskModelSheet(gateway: gateway, current: model) { model = $0 }
            }
            .sheet(isPresented: $choosingSkills) {
                if let assignee { TaskSkillsSheet(gateway: gateway, profileId: assignee, chosen: skills) { skills = $0 } }
            }
            .sheet(item: $clash) { clash in
                EditClashSheet(what: "This task", clashes: clash.clashes) { newer in
                    guard let opened else { return }
                    let kept = words.onto(clash.now, opened: opened, newer: newer)
                    title = kept.title
                    details = kept.body
                    self.opened = clash.now
                    sent = nil
                    save()
                }
            }
            .modifier(TaskFilePicking(photos: $photos, choosingPhotos: $choosingPhotos, choosingFiles: $choosingFiles,
                                      fetching: $fetching, add: { files.append($0) }, failed: { problem = $0 }))
            .onAppear {
                if let task {
                    guard opened == nil else { return }
                    title = task.title
                    details = task.body ?? ""
                    opened = TaskWordsEdit(task)
                } else {
                    assignee = starting
                    titleFocused = true
                }
            }
            .onChange(of: assignee) { _, _ in skills = [] }  // skills are each agent's own
        }
        .interactiveDismissDisabled(changed || saving != nil)
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(LK.Typography.headline).padding(.leading, 4).accessibilityAddTraits(.isHeader)
    }

    private var who: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            heading("Who's it for?")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(gateway.profiles) { agent in
                        face(agent.profile_id, agent.name)
                    }
                    face(nil, "Nobody yet")
                }
                .padding(.horizontal, LK.Spacing.lg)
            }
            .padding(.horizontal, -LK.Spacing.lg)
        }
    }

    private func face(_ id: String?, _ name: String) -> some View {
        let picked = assignee == id
        return Button { withAnimation(LK.Motion.snap) { assignee = id } } label: {
            VStack(spacing: 5) {
                TaskAgentAvatar(agent: TaskAgent(id, on: gateway), size: 50)
                    .padding(5)
                    .overlay { Circle().strokeBorder(LK.Palette.accent, lineWidth: picked ? 2.5 : 0) }
                Text(name).font(LK.Typography.caption.weight(picked ? .semibold : .regular))
                    .foregroundStyle(picked ? .primary : .secondary).lineLimit(1)
                    .frame(maxWidth: typeSize.isAccessibilitySize ? 180 : 76)
            }
        }
        .buttonStyle(.lkPressable)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityAddTraits(picked ? [.isButton, .isSelected] : .isButton)
    }

    private var when: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.xs) {
            heading("Due")
            LKFlow(spacing: 8, lineSpacing: 2) {
                LKChip(title: "No date", selected: due == nil) { due = nil; pickingDay = false }
                LKChip(title: "Today", selected: isDue(0)) { due = day(0); pickingDay = false }
                LKChip(title: "Tomorrow", selected: isDue(1)) { due = day(1); pickingDay = false }
                LKChip(symbol: "calendar", title: customDay ?? "Pick a day", selected: customDay != nil) {
                    due = due ?? day(2)
                    withAnimation(LK.Motion.snap) { pickingDay.toggle() }
                }
            }
            if pickingDay {
                DatePicker("Due", selection: Binding(get: { due ?? Date() }, set: { due = KanbanBoard.endOfDay($0) }),
                           in: Calendar.current.startOfDay(for: Date())..., displayedComponents: .date)
                    .datePickerStyle(.graphical)
                    .tint(LK.Palette.accent)
                    .lkSoftCard()
            }
        }
    }

    private func day(_ offset: Int) -> Date {
        KanbanBoard.endOfDay(Calendar.current.date(byAdding: .day, value: offset, to: Date()) ?? Date())
    }
    private func isDue(_ offset: Int) -> Bool { due.map { Calendar.current.isDate($0, inSameDayAs: day(offset)) } ?? false }
    private var customDay: String? {
        guard let due, !isDue(0), !isDue(1) else { return nil }
        return due.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
    }

    private var importance: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.xs) {
            heading("How important?")
            LKFlow(spacing: 8, lineSpacing: 2) {
                ForEach(KanbanBoard.priorities.reversed(), id: \.self) { value in
                    LKChip(symbol: value > 0 ? "flag.fill" : nil, tint: value > 0 ? LK.Palette.warning : LK.Palette.accent,
                              title: KanbanBoard.priorityName(value), selected: priority == value) { priority = value }
                }
            }
        }
    }

    private var attachments: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            heading("Files")
            if !files.isEmpty {
                LKAttachmentStrip(files) { file in files.removeAll { $0.id == file.id } }.padding(.horizontal, -LK.Spacing.lg)
            }
            if fetching > 0 { TaskFetchingRow(count: fetching) }
            LKFlow(spacing: 8, lineSpacing: 2) {
                LKPillButton("Photos", systemImage: "photo") { hideKeyboard(); choosingPhotos = true }
                LKPillButton("Files", systemImage: "paperclip") { hideKeyboard(); choosingFiles = true }
            }
        }
        .disabled(saving != nil)
    }

    private var moreOptions: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { withAnimation(LK.Motion.snap) { more.toggle() } } label: {
                HStack {
                    Text("More Options").font(LK.Typography.headline)
                    Spacer()
                    Image(systemName: "chevron.down").rotationEffect(.degrees(more ? 180 : 0)).foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if more {
                Divider()
                LKFactRow("Waits On", "link", value: waitsOn.isEmpty ? "Nothing" : "\(waitsOn.count) task\(waitsOn.count == 1 ? "" : "s")") {
                    choosingWaits = true
                }
                Divider()
                LKFactRow("Model", "cpu", value: model?.name ?? "The agent's own") { choosingModel = true }
                Divider()
                LKMenuRow("Reasoning", "brain", words: ChatSettingsWords.reasoningNote, value: KanbanBoard.effortName(effort)) {
                    Button("As the agent's") { effort = nil }
                    ForEach(KanbanBoard.efforts, id: \.self) { level in Button(KanbanBoard.effortName(level)) { effort = level } }
                }
                Divider()
                LKFactRow("Skills", "sparkles", value: assignee == nil ? "Choose an agent first" : skills.isEmpty ? "None extra" : "\(skills.count)") {
                    choosingSkills = true
                }
                .disabled(assignee == nil)
                Divider()
                LKMenuRow("Time Limit", "timer", value: minutes.map { KanbanBoard.duration(Double($0 * 60)) } ?? "None") {
                    Button("None") { minutes = nil }
                    ForEach([15, 30, 60, 120, 240, 480], id: \.self) { m in
                        Button(KanbanBoard.duration(Double(m * 60))) { minutes = m }
                    }
                }
                Divider()
                Toggle(isOn: $goal) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Keep Going Until It's Done")
                        Text("The agent checks its own work and carries on. Uses more AI.").font(LK.Typography.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 10)
                Divider()
                Toggle(isOn: $triage) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Hold It for Now")
                        Text("It waits in “To Sort Out” until you start it.").font(LK.Typography.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 10)
            }
        }
        .tint(LK.Palette.accent)
        .lkSoftCard(padding: 14)
    }

    /// Before choosing files: it came back over the ones you just chose.
    private func hideKeyboard() {
        titleFocused = false
        detailsFocused = false
    }

    private func save() {
        guard canSave else { return }
        hideKeyboard()
        saving = isNew ? (adding.unsure ? "Checking the board…" : "Adding…") : "Saving…"
        problem = nil
        Task {
            defer { saving = nil }
            if let task { await change(task.id) } else { await add() }
        }
    }

    /// Sends only the words you changed, after a look at the task as it is now.
    private func change(_ id: String) async {
        guard let start = opened else { return }
        let mine = words
        do {
            guard sent != nil || mine != start else { return dismiss() }
            let fresh = try await gateway.kanbanTask(id, board: board.board).task
            let now = TaskWordsEdit(fresh)
            let base = start.after(sent, now: now)
            opened = base
            let clashes = mine.clashes(opened: base, now: now)
            guard clashes.isEmpty else { return clash = Clash(now: now, clashes: clashes) }
            let edit = mine.edit(from: base)
            if edit == KanbanEdit() {
                saved(fresh)  // an earlier try got it all there
            } else {
                sent = mine
                saved(try await gateway.editTask(id, on: board.board, edit))
            }
            dismiss()
        } catch {
            problem = OneAdd.replyLost(error) ? "The connection dropped, so this may not be saved yet. Your words are still here: tap Save again."
                : error.localizedDescription
        }
    }

    private func add() async {
        do {
            var card = try await onTheBoard()
            made = card
            let total = files.count
            while let file = files.first {
                saving = total == 1 ? "Sending the file…" : "Sending \(total - files.count + 1) of \(total)…"
                do {
                    card = try await gateway.attachToTask(card.id, on: board.board, file)
                } catch {
                    if OneAdd.replyLost(error) { unsureFile = file.id }
                    throw error
                }
                files.removeAll { $0.id == file.id }
            }
            if card.status == "triage" && !triage {
                card = try await gateway.moveTask(card.id, on: board.board, to: waitsOn.isEmpty ? "ready" : "todo")
            }
            saved(card)
            dismiss()
        } catch {
            if made != nil {
                problem = "The task is on the board (held in “To Sort Out”), but something didn't finish: \(error.localizedDescription) Tap Add Task to try again."
            } else if adding.unsure {
                problem = "It may have been added: the connection dropped before Hermes answered. Check and Add looks at the board first, so you don't get it twice."
            } else {
                problem = error.localizedDescription
            }
        }
    }

    /// The task, added now or by an earlier try.
    private func onTheBoard() async throws -> KanbanCard {
        if let made {
            // What an earlier try got done, though the reply was lost: the file, or starting it.
            let now = try await gateway.kanbanTask(made.id, board: board.board)
            if let file = files.first(where: { $0.id == unsureFile }),
               now.attachments?.contains(where: { $0.name == file.name && $0.size == file.size }) == true {
                files.removeAll { $0.id == file.id }
            }
            unsureFile = nil
            return now.task
        }
        if !adding.unsure { before = board.tasks }
        let body = words.body
        return try await adding.add(on: gateway) {
            KanbanBoard.added(cleanTitle, for: assignee, priority: priority, among: try await gateway.kanbanBoard(board.board).tasks, before: before)
        } send: { id in
            saving = "Adding…"
            return try await gateway.createTask(
                on: board.board, title: cleanTitle, body: body.isEmpty ? nil : body, assignee: assignee, priority: priority,
                // With files, it waits in “To Sort Out” until they're on it, so no agent starts without them.
                waitsOn: waitsOn.sorted(), triage: triage || !files.isEmpty, due: due, model: model?.model, provider: model?.provider,
                effort: effort, goal: goal, maxMinutes: minutes, skills: skills.sorted(), requestId: id)
        }
    }
}

/// Photos and files for a task, from the phone.
struct TaskFilePicking: ViewModifier {
    @Binding var photos: [PhotosPickerItem]
    @Binding var choosingPhotos: Bool
    @Binding var choosingFiles: Bool
    /// How many picked photos are still being fetched: a video or one in iCloud takes a while.
    @Binding var fetching: Int
    let add: (LKPendingAttachment) -> Void
    let failed: (String) -> Void

    func body(content: Content) -> some View {
        content
            .photosPicker(isPresented: $choosingPhotos, selection: $photos, maxSelectionCount: 10, matching: .any(of: [.images, .videos]))
            .onChange(of: photos) { _, items in
                guard !items.isEmpty else { return }
                photos = []
                fetching += items.count
                Task {
                    for (index, item) in items.enumerated() {
                        do { add(try await AttachmentImport.fromPhotos(item, index: index)) } catch { failed(error.localizedDescription) }
                        fetching -= 1
                    }
                }
            }
            .fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                do { for url in try result.get() { add(try AttachmentImport.fromFile(url)) } } catch { failed(error.localizedDescription) }
            }
    }
}

/// "Getting 3 photos…", between choosing them and having them.
struct TaskFetchingRow: View {
    let count: Int

    var body: some View {
        HStack(spacing: LK.Spacing.sm) {
            ProgressView()
            Text(count == 1 ? "Getting it ready…" : "Getting \(count) ready…").font(LK.Typography.subheadline).foregroundStyle(.secondary)
        }
        .frame(minHeight: 36)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Model and skills

struct TaskModelChoice: Equatable {
    let model: String
    /// "" when only the ID is known.
    let provider: String
    var name: String { model.split(separator: "/").last.map(String.init) ?? model }

    /// In the list, from this very provider (several can have the same model).
    func isListed(in providers: [KanbanModelProvider]) -> Bool {
        providers.contains { $0.slug == provider && $0.models.contains(model) }
    }
}

extension TaskModelChoice {
    /// What a task or cron job has now; nil: the agent's own.
    init?(_ model: String?, provider: String?) {
        guard let model, !model.isEmpty else { return nil }
        self.init(model: model, provider: provider ?? "")
    }
}

/// Which model does this one task, or this cron job (nil: the agent's own).
struct TaskModelSheet: View {
    let gateway: GatewayClient
    var title = "Model for This Task"
    /// Any model's ID can be typed too.
    var takesIDs = false
    let current: TaskModelChoice?
    /// Only when it's another one than now.
    let pick: (TaskModelChoice?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var providers: [KanbanModelProvider]?
    @State private var problem: String?
    @State private var query = ""

    /// What's typed, when it could be an ID the list doesn't have.
    private var typed: String? {
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard takesIDs, !words.isEmpty, !words.contains(where: \.isWhitespace),
              providers?.contains(where: { $0.models.contains(words) }) != true else { return nil }
        return words
    }
    private var nothing: Bool {
        guard let providers, !query.isEmpty, typed == nil else { return false }
        return !providers.contains { provider in provider.models.contains { LKModelText.matches(query, in: [$0, provider.name]) } }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: LK.Spacing.sm) {
                    LKSearchField(takesIDs ? "Search, or type a model's ID" : "Search models", text: $query).padding(.bottom, 4)
                    if query.isEmpty {
                        row("The agent's own", nil, picked: current == nil)
                        // Not one of the list's, or from another provider: it stays as it is, provider and all.
                        if let current, providers != nil || problem != nil, !current.isListed(in: providers ?? []) {
                            LKDayHeader("Chosen Now")
                            row(current.provider.isEmpty ? current.model : "\(current.model) (\(providerName(current.provider)))", current, picked: true)
                        }
                    }
                    ForEach(providers ?? []) { provider in
                        let models = provider.models.filter { LKModelText.matches(query, in: [$0, provider.name]) }
                        if !models.isEmpty {
                            LKDayHeader(provider.name)
                            ForEach(models, id: \.self) { model in
                                let choice = TaskModelChoice(model: model, provider: provider.slug)
                                row(model, choice, picked: choice == current)
                            }
                        }
                    }
                    if let typed {
                        LKDayHeader("By ID")
                        row("Use “\(typed)”", TaskModelChoice(model: typed, provider: ""), picked: typed == current?.model)
                    }
                    if nothing { Text("No models with “\(query)”.").foregroundStyle(.secondary).padding(.vertical, LK.Spacing.xl) }
                    if let problem { LKNotice(.warning, problem) }
                    if providers == nil && problem == nil { ProgressView().frame(maxWidth: .infinity).padding(LK.Spacing.xl) }
                }
                .padding(LK.Spacing.lg)
            }
            .scrollDismissesKeyboard(.immediately)
            .background(LK.Canvas.page.ignoresSafeArea())
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .task {
                do { providers = try await gateway.taskModels() } catch {
                    problem = (error as? HostError)?.code == "INVALID_MESSAGE"
                        ? "Update the Lekora plugin on your Hermes instance to see its models here.\(takesIDs ? " You can still type an ID." : "")"
                        : error.localizedDescription + (takesIDs ? " You can still type an ID." : "")
                }
            }
        }
    }

    private func providerName(_ slug: String) -> String { providers?.first { $0.slug == slug }?.name ?? slug }

    private func row(_ title: String, _ choice: TaskModelChoice?, picked: Bool) -> some View {
        Button {
            if !picked { pick(choice) }  // the one it has already: nothing changes, nor its provider
            dismiss()
        } label: {
            HStack {
                Text(title).font(LK.Typography.body.weight(.medium)).foregroundStyle(.primary).multilineTextAlignment(.leading)
                Spacer()
                if picked { Image(systemName: "checkmark.circle.fill").foregroundStyle(LK.Palette.accent) }
            }
            .lkSoftCard()
        }
        .buttonStyle(.lkPressable)
        .accessibilityAddTraits(picked ? .isSelected : [])
    }
}

/// Skills the agent loads for this task, from its own.
private struct TaskSkillsSheet: View {
    let gateway: GatewayClient
    let profileId: String
    let chosen: Set<String>
    let done: (Set<String>) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var skills: [SkillInfo]?
    @State private var picked: Set<String> = []
    @State private var problem: String?
    @State private var query = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: LK.Spacing.sm) {
                    LKSearchField("Search skills", text: $query).padding(.bottom, 4)
                    ForEach((skills ?? []).filter { $0.enabled && LKModelText.matches(query, in: [$0.name, $0.description]) }) { skill in
                        Button {
                            if picked.remove(skill.name) == nil { picked.insert(skill.name) }
                        } label: {
                            HStack(alignment: .top) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(skill.name).font(LK.Typography.body.weight(.semibold)).foregroundStyle(.primary)
                                    Text(skill.description).font(LK.Typography.subheadline).foregroundStyle(.secondary).lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                }
                                Spacer()
                                Image(systemName: picked.contains(skill.name) ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(picked.contains(skill.name) ? AnyShapeStyle(LK.Palette.accent) : AnyShapeStyle(.tertiary))
                            }
                            .lkSoftCard()
                        }
                        .buttonStyle(.lkPressable)
                        .accessibilityAddTraits(picked.contains(skill.name) ? .isSelected : [])
                    }
                    if let problem {
                        LKEmpty.failed("Couldn't Load Skills", problem) { Task { await load() } }
                    } else if skills == nil {
                        LKLoading()
                    } else if skills?.contains(where: \.enabled) != true {
                        LKEmpty("No Skills", "This agent has none yet.", symbol: "sparkles")
                    } else if !query.isEmpty, skills?.contains(where: { $0.enabled && LKModelText.matches(query, in: [$0.name, $0.description]) }) != true {
                        Text("No skills with “\(query)”.").foregroundStyle(.secondary).padding(.vertical, LK.Spacing.xl)
                    }
                }
                .padding(LK.Spacing.lg)
            }
            .scrollDismissesKeyboard(.immediately)
            .background(LK.Canvas.page.ignoresSafeArea())
            .navigationTitle("Skills")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { done(picked); dismiss() } }
            }
            .task {
                picked = chosen
                await load()
            }
        }
    }

    private func load() async {
        problem = nil
        do { skills = try await gateway.skills(for: profileId) } catch { problem = error.localizedDescription }
    }
}
