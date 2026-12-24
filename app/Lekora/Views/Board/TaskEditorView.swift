import PhotosUI
import SwiftUI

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
    @State private var title = ""
    @State private var details = ""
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
    @FocusState private var titleFocused: Bool
    @FocusState private var detailsFocused: Bool

    private var isNew: Bool { task == nil }
    private var cleanTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool { !cleanTitle.isEmpty && saving == nil && fetching == 0 }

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
                    if isNew {
                        who
                        when
                        importance
                        attachments
                        moreOptions
                    }
                    if let problem { LKNotice(.warning, problem) }
                    LKPrimaryButton(saving ?? (isNew ? "Add Task" : "Save")) { save() }.disabled(!canSave)
                }
                .padding(LK.Spacing.lg)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(LK.Canvas.page.ignoresSafeArea())
            .navigationTitle(isNew ? "New Task" : "Edit Task")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                // Up here too, so a quick task needs no scrolling past the keyboard.
                ToolbarItem(placement: .confirmationAction) { Button(isNew ? "Add" : "Save") { save() }.disabled(!canSave) }
            }
            .sheet(isPresented: $choosingWaits) {
                TaskPickSheet(gateway: gateway, board: board, chosen: waitsOn) { waitsOn = $0 }
            }
            .sheet(isPresented: $choosingModel) {
                TaskModelSheet(gateway: gateway, current: model?.model) { model = $0 }
            }
            .sheet(isPresented: $choosingSkills) {
                if let assignee { TaskSkillsSheet(gateway: gateway, profileId: assignee, chosen: skills) { skills = $0 } }
            }
            .modifier(TaskFilePicking(photos: $photos, choosingPhotos: $choosingPhotos, choosingFiles: $choosingFiles,
                                      fetching: $fetching, add: { files.append($0) }, failed: { problem = $0 }))
            .onAppear {
                if let task {
                    title = task.title
                    details = task.body ?? ""
                } else {
                    assignee = startsFor.flatMap { id in gateway.profiles.contains { $0.profile_id == id } ? id : nil }
                    titleFocused = true
                }
            }
            .onChange(of: assignee) { _, _ in skills = [] }  // skills are each agent's own
        }
        .interactiveDismissDisabled(isNew && !cleanTitle.isEmpty || saving != nil)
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
                    .foregroundStyle(picked ? .primary : .secondary).lineLimit(1).frame(maxWidth: 76)
            }
        }
        .buttonStyle(.lkPressable)
        .accessibilityAddTraits(picked ? .isSelected : [])
    }

    private var when: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.xs) {
            heading("Due")
            TaskFlow(spacing: 8, lineSpacing: 2) {
                BoardChip(title: "No date", selected: due == nil) { due = nil; pickingDay = false }
                BoardChip(title: "Today", selected: isDue(0)) { due = day(0); pickingDay = false }
                BoardChip(title: "Tomorrow", selected: isDue(1)) { due = day(1); pickingDay = false }
                BoardChip(symbol: "calendar", title: customDay ?? "Pick a day", selected: customDay != nil) {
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
            TaskFlow(spacing: 8, lineSpacing: 2) {
                ForEach(KanbanBoard.priorities.reversed(), id: \.self) { value in
                    BoardChip(symbol: value > 0 ? "flag.fill" : nil, tint: value > 0 ? LK.Palette.warning : LK.Palette.accent,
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
            TaskFlow(spacing: 8, lineSpacing: 2) {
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
                TaskFactRow("Waits on", "link", value: waitsOn.isEmpty ? "Nothing" : "\(waitsOn.count) task\(waitsOn.count == 1 ? "" : "s")") {
                    choosingWaits = true
                }
                Divider()
                TaskFactRow("Model", "cpu", value: model?.name ?? "The agent's own") { choosingModel = true }
                Divider()
                TaskMenuRow("Thinking", "brain", value: KanbanBoard.effortName(effort)) {
                    Button("As the agent's") { effort = nil }
                    ForEach(KanbanBoard.efforts, id: \.self) { level in Button(KanbanBoard.effortName(level)) { effort = level } }
                }
                Divider()
                TaskFactRow("Skills", "sparkles", value: assignee == nil ? "Choose an agent first" : skills.isEmpty ? "None extra" : "\(skills.count)") {
                    choosingSkills = true
                }
                .disabled(assignee == nil)
                Divider()
                TaskMenuRow("Time limit", "timer", value: minutes.map { KanbanBoard.duration(Double($0 * 60)) } ?? "None") {
                    Button("None") { minutes = nil }
                    ForEach([15, 30, 60, 120, 240, 480], id: \.self) { m in
                        Button(KanbanBoard.duration(Double(m * 60))) { minutes = m }
                    }
                }
                Divider()
                Toggle(isOn: $goal) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Keep going until it's done")
                        Text("The agent checks its own work and carries on. Uses more AI.").font(LK.Typography.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 10)
                Divider()
                Toggle(isOn: $triage) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Hold it for now")
                        Text("It waits in Triage until you start it.").font(LK.Typography.caption).foregroundStyle(.secondary)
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
        let body = details.trimmingCharacters(in: .whitespacesAndNewlines)
        saving = isNew ? "Adding…" : "Saving…"
        problem = nil
        Task {
            defer { saving = nil }
            do {
                if let task {
                    saved(try await gateway.editTask(task.id, on: board.board, KanbanEdit(title: cleanTitle, body: body)))
                    return dismiss()
                }
                var card: KanbanCard
                if let made {
                    card = made
                } else {
                    card = try await gateway.createTask(
                        on: board.board, title: cleanTitle, body: body.isEmpty ? nil : body, assignee: assignee, priority: priority,
                        // With files, it waits in Triage until they're on it, so no agent starts without them.
                        waitsOn: waitsOn.sorted(), triage: triage || !files.isEmpty, due: due, model: model?.model, provider: model?.provider,
                        effort: effort, goal: goal, maxMinutes: minutes, skills: skills.sorted())
                    made = card
                }
                let total = files.count
                while let file = files.first {
                    saving = total == 1 ? "Sending the file…" : "Sending \(total - files.count + 1) of \(total)…"
                    card = try await gateway.attachToTask(card.id, on: board.board, file)
                    files.removeAll { $0.id == file.id }
                }
                if card.status == "triage" && !triage {
                    card = try await gateway.moveTask(card.id, on: board.board, to: waitsOn.isEmpty ? "ready" : "todo")
                }
                saved(card)
                dismiss()
            } catch {
                problem = made == nil ? error.localizedDescription
                    : "The task is on the board (held in Triage), but something didn't finish: \(error.localizedDescription) Tap Add Task to try again."
            }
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

// MARK: - Rows that say a thing and change it

/// "Due — Tomorrow ›": what something is; tap to change it.
struct TaskFactRow: View {
    let title: String
    let symbol: String
    let value: String
    var tint: Color?
    let action: () -> Void

    init(_ title: String, _ symbol: String, value: String, tint: Color? = nil, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.value = value
        self.tint = tint
        self.action = action
    }

    var body: some View {
        Button(action: action) { TaskFactLabel(title: title, symbol: symbol, value: value, tint: tint, glyph: "chevron.right") }
            .buttonStyle(.plain)
    }
}

/// The same with a few fixed choices.
struct TaskMenuRow<Choices: View>: View {
    let title: String
    let symbol: String
    let value: String
    var tint: Color?
    let choices: Choices

    init(_ title: String, _ symbol: String, value: String, tint: Color? = nil, @ViewBuilder choices: () -> Choices) {
        self.title = title
        self.symbol = symbol
        self.value = value
        self.tint = tint
        self.choices = choices()
    }

    var body: some View {
        Menu { choices } label: { TaskFactLabel(title: title, symbol: symbol, value: value, tint: tint, glyph: "chevron.up.chevron.down") }
            .buttonStyle(.plain)
    }
}

private struct TaskFactLabel: View {
    let title: String
    let symbol: String
    let value: String
    let tint: Color?
    let glyph: String
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 24

    var body: some View {
        HStack(spacing: LK.Spacing.md) {
            Image(systemName: symbol).foregroundStyle(tint ?? LK.Palette.accent).frame(width: iconWidth)
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading) { Text(title); valueText }
                Spacer(minLength: 0)
            } else {
                Text(title)
                Spacer(minLength: LK.Spacing.sm)
                valueText
            }
            Image(systemName: glyph).font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .foregroundStyle(.primary)
        .frame(minHeight: 48)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var valueText: some View {
        Text(value).foregroundStyle(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.secondary)).lineLimit(2)
            .multilineTextAlignment(typeSize.isAccessibilitySize ? .leading : .trailing)
    }
}

// MARK: - Model and skills

struct TaskModelChoice: Equatable {
    let model: String
    let provider: String
    var name: String { model.split(separator: "/").last.map(String.init) ?? model }
}

/// Which model does this one task (nil: the agent's own).
struct TaskModelSheet: View {
    let gateway: GatewayClient
    let current: String?
    let pick: (TaskModelChoice?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var providers: [KanbanModelProvider]?
    @State private var problem: String?
    @State private var query = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: LK.Spacing.sm) {
                    LKSearchField("Search models", text: $query).padding(.bottom, 4)
                    if query.isEmpty {
                        row("The agent's own", nil, picked: current == nil)
                    }
                    ForEach(providers ?? []) { provider in
                        let models = provider.models.filter { LKModelText.matches(query, in: [$0, provider.name]) }
                        if !models.isEmpty {
                            LKDayHeader(provider.name)
                            ForEach(models, id: \.self) { model in
                                row(model, TaskModelChoice(model: model, provider: provider.slug), picked: model == current)
                            }
                        }
                    }
                    if let problem { LKNotice(.warning, problem) }
                    if providers == nil && problem == nil { ProgressView().frame(maxWidth: .infinity).padding(LK.Spacing.xl) }
                }
                .padding(LK.Spacing.lg)
            }
            .scrollDismissesKeyboard(.immediately)
            .background(LK.Canvas.page.ignoresSafeArea())
            .navigationTitle("Model for This Task")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .task {
                do { providers = try await gateway.taskModels() } catch { problem = error.localizedDescription }
            }
        }
    }

    private func row(_ title: String, _ choice: TaskModelChoice?, picked: Bool) -> some View {
        Button {
            pick(choice)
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
                    }
                    if let problem { LKNotice(.warning, problem) }
                    if skills == nil && problem == nil { ProgressView().padding(LK.Spacing.xl) }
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
                do { skills = try await gateway.skills(for: profileId) } catch { problem = error.localizedDescription }
            }
        }
    }
}
