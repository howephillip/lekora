import SwiftUI

/// A new cron job, or editing one (docs/scheduler.md): describe it and Hermes' model fills it in; or say what
/// to do and when yourself, with chips and pickers or in your own words. Hermes says what it understood and
/// the next times it runs. The rest is folded away in Advanced.
struct ScheduleEditorView: View {
    @ObservedObject var gateway: GatewayClient
    /// nil: a new one.
    let job: ScheduleJob?
    /// The agent it's for (nil: chosen here).
    let profileId: String?
    let saved: (ScheduleJob) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var form: ScheduleForm
    /// The form as it opened, to tell whether there's anything to lose.
    @State private var start: ScheduleForm
    /// Editing: the job as it was when you opened it (the page behind may load a newer one meanwhile).
    @State private var opened: ScheduleJob?
    /// Editing: the form as it was last sent, while its reply hasn't come.
    @State private var sent: ScheduleForm?
    /// Changed elsewhere too, since: which to keep?
    @State private var clash: Clash?
    @StateObject private var adding = ScheduleAdd()
    @State private var unsure = false
    @State private var choosingModel = false
    @State private var agent: String
    @State private var describing = ""
    @State private var drafting = false
    @State private var drafted = false
    @State private var heard = Heard()
    @State private var advanced: Bool
    @State private var choosingSkills = false
    @State private var saving = false
    /// What didn't work, and with what ("Couldn't Draft It").
    @State private var problem: (title: String, words: String)?
    @FocusState private var writing: Bool

    /// What Hermes made of a schedule: which one, and its answer.
    private struct Heard {
        var text = ""
        var preview: SchedulePreview?
        var problem: String?
        /// Hermes can't read it, so it can't be saved.
        var refused = false
    }

    /// `startsFor`: the agent a new one starts with; `startsAdvanced`: opens with Advanced unfolded.
    init(gateway: GatewayClient, job: ScheduleJob?, profileId: String?, startsFor: String? = nil, startsAdvanced: Bool = false,
         saved: @escaping (ScheduleJob) -> Void) {
        self.gateway = gateway
        self.job = job
        self.profileId = profileId
        self.saved = saved
        let ids = gateway.profiles.map(\.profile_id)
        let form = job.map(ScheduleForm.init) ?? ScheduleForm()
        _form = State(initialValue: form)
        _start = State(initialValue: form)
        _opened = State(initialValue: job)
        _agent = State(initialValue: profileId ?? startsFor.flatMap { ids.contains($0) ? $0 : nil } ?? ids.first ?? "")
        _advanced = State(initialValue: startsAdvanced)
    }

    private var isNew: Bool { job == nil }
    /// Fields don't wrap their grey hints, so with very large text they're short, and chips go without their symbols.
    private var big: Bool { typeSize.isAccessibilitySize }
    private var wish: String { describing.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canDraft: Bool { !drafting && !wish.isEmpty && !agent.isEmpty }
    /// Hermes' answer, when it's about the schedule as it is now.
    private var answer: Heard? { heard.text == form.scheduleText ? heard : nil }
    private var changed: Bool { form != start || !wish.isEmpty }

    private struct Clash: Identifiable {
        let now: ScheduleJob
        let clashes: [EditClash]
        let id = UUID()
    }
    private var canSave: Bool { form.isComplete && answer?.refused != true && !saving && !drafting && !agent.isEmpty }

    var body: some View {
        NavigationStack {
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: LK.Spacing.lg) {
                        if isNew { describe(scroll) }
                        if isNew && profileId == nil && gateway.profiles.count > 1 { who }
                        what.id("what")
                        when
                        moreOptions.id("advanced")
                    }
                    .disabled(unsure)  // it may be there already: what was sent stays as it is until that's settled
                    .padding(LK.Spacing.lg)
                }
                .scrollDismissesKeyboard(.interactively)
                .onAppear { if advanced { scroll.scrollTo("advanced", anchor: .top) } }
            }
            .background(LK.Canvas.page.ignoresSafeArea())
            .lkBottomBar {
                if unsure {
                    LKNotice(.warning, "It may have been added: the connection dropped before Hermes answered. Check and Add looks at the list first, so it doesn't run twice.")
                }
                LKPrimaryButton(saving ? (unsure ? "Checking…" : isNew ? "Adding…" : "Saving…") : unsure ? "Check and Add" : isNew ? "Add Cron Job" : "Save") { save() }
                    .disabled(!canSave)
                    .background(LK.Canvas.page, in: Capsule())  // unavailable glass lets the page's words through
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)  // always in reach, without covering the page
            }
            .navigationTitle(isNew ? "New Cron Job" : "Edit Cron Job")
            .navigationSubtitle(isNew && profileId == nil ? "" : gateway.agentName(agent))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { FormCancelButton(changed: changed) { dismiss() }.disabled(saving) }
            }
            .sheet(isPresented: $choosingSkills) {
                ScheduleSkillsSheet(gateway: gateway, profileId: agent, chosen: form.skills) { form.skills = $0 }
            }
            .sheet(isPresented: $choosingModel) {
                TaskModelSheet(gateway: gateway, title: "Model for This Job", takesIDs: true,
                               current: TaskModelChoice(form.model, provider: form.provider)) {
                    form.model = $0?.model ?? ""
                    form.provider = $0?.provider ?? ""
                }
            }
            .sheet(item: $clash) { clash in
                EditClashSheet(what: "This cron job", clashes: clash.clashes) { newer in
                    guard let opened else { return }
                    form = form.onto(clash.now, opened: opened, newer: newer)
                    self.opened = clash.now
                    sent = nil
                    save()
                }
            }
            .alert(problem?.title ?? "", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(problem?.words ?? "")
            }
            .onChange(of: agent) { _, _ in form.skills = [] }  // skills are each agent's own
            .task(id: form.scheduleText) { await ask(form.scheduleText) }
        }
        .interactiveDismissDisabled(saving || drafting || changed)
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(LK.Typography.headline).padding(.leading, 4).accessibilityAddTraits(.isHeader)
    }

    // MARK: - Describe it

    private static let ideas = [
        ("Morning Summary", "sun.max", "Every weekday at 8, summarise my unread email and what needs a reply"),
        ("Weekly Check-In", "calendar", "Every Friday at 4, ask me how the week went and list what's left"),
        ("Reminder", "bell", "Tomorrow at 10, remind me to call the dentist"),
    ]

    private func describe(_ scroll: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: LK.Spacing.md) {
            HStack(alignment: .firstTextBaseline, spacing: LK.Spacing.sm) {
                Image(systemName: "sparkles").foregroundStyle(LK.Palette.accent).accessibilityHidden(true)
                Text("Describe It")
            }
            .font(LK.Typography.title)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            if big { Text("What should happen, and when? Just say it in your own words.") }
            TextField(big ? "Your words" : "What should happen, and when? Just say it in your own words.", text: $describing, axis: .vertical)
                .lineLimit(2...8)
                .focused($writing)
                .padding(12)
                .background(LK.Canvas.card, in: RoundedRectangle(cornerRadius: LK.Radius.small, style: .continuous))
            if wish.isEmpty {
                LKFlow(spacing: 8, lineSpacing: 2) {
                    ForEach(Self.ideas, id: \.0) { idea in
                        LKChip(symbol: big ? nil : idea.1, title: idea.0, selected: false) { describing = idea.2 }
                            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                            .accessibilityHint("Fills in an example")
                    }
                }
            } else {
                HStack(spacing: LK.Spacing.md) {
                    LKPillButton(drafting ? "Drafting…" : "Draft It for Me", systemImage: "sparkles", filled: true) { draft(scroll) }
                        .disabled(!canDraft)
                    if drafting { ProgressView() }
                }
            }
            Text(drafted ? "Filled in below. Check it, change anything, then add it."
                 : "Hermes' model fills in the rest from your words. Nothing is made until you add it.")
                .font(LK.Typography.footnote).foregroundStyle(.secondary)
        }
        .lkSoftCard(padding: 16, tint: LK.Palette.accent)
    }

    // MARK: - Who and what

    private var who: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            heading("Who Does It?")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(gateway.profiles) { profile in
                        let id = profile.profile_id
                        let picked = agent == id
                        Button { withAnimation(LK.Motion.snap) { agent = id } } label: {
                            VStack(spacing: 5) {
                                LKAgentAvatar(id: id, palette: gateway.avatarPalettes[id], size: 50)
                                    .padding(5)
                                    .overlay { Circle().strokeBorder(LK.Palette.accent, lineWidth: picked ? 2.5 : 0) }
                                Text(profile.name).font(LK.Typography.caption.weight(picked ? .semibold : .regular))
                                    .foregroundStyle(picked ? .primary : .secondary).lineLimit(1)
                                    .frame(maxWidth: typeSize.isAccessibilitySize ? 180 : 76)
                            }
                        }
                        .buttonStyle(.lkPressable)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(profile.name)
                        .accessibilityAddTraits(picked ? [.isButton, .isSelected] : .isButton)
                    }
                }
                .padding(.horizontal, LK.Spacing.lg)
            }
            .padding(.horizontal, -LK.Spacing.lg)
            .sensoryFeedback(.selection, trigger: agent)
        }
    }

    private var what: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            heading("What to Do")
            VStack(alignment: .leading, spacing: LK.Spacing.md) {
                TextField(big ? "The task" : "What should the agent do each time?", text: $form.prompt, axis: .vertical)
                    .lineLimit(3...12)
                    .focused($writing)
                Divider()
                TextField(big ? "Name" : "Name (optional)", text: $form.name, axis: .vertical)
                    .font(LK.Typography.body.weight(.semibold))
                    .focused($writing)
            }
            .lkSoftCard(padding: 16)
        }
    }

    // MARK: - When

    private var when: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            heading("When")
            if form.usesCron {
                VStack(alignment: .leading, spacing: LK.Spacing.xs) {
                    Text("The cron expression in Advanced says when.").font(LK.Typography.subheadline).foregroundStyle(.secondary)
                    LKPillButton("Choose Here Instead", systemImage: "arrow.uturn.backward") { form.cron = "" }
                }
                .lkSoftCard(padding: 16)
            } else {
                LKFlow(spacing: 8, lineSpacing: 2) {
                    ForEach(ScheduleForm.Kind.allCases) { kind in
                        LKChip(symbol: big ? nil : kind.symbol, title: kind.rawValue, selected: form.kind == kind) {
                            writing = false
                            withAnimation(LK.Motion.respecting(reduceMotion, LK.Motion.snap)) { form.kind = kind }
                        }
                    }
                }
                .sensoryFeedback(.selection, trigger: form.kind)
                pickers
            }
            TimelineView(.everyMinute) { context in previewCard(now: context.date) }
        }
    }

    private var pickers: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.md) {
            switch form.kind {
            case .every:
                LKFlow(spacing: 8, lineSpacing: 2) {
                    LKChip(title: "Hours", fill: LK.Canvas.page, selected: form.everyHours) { form.everyHours = true }
                    LKChip(title: "Minutes", fill: LK.Canvas.page, selected: !form.everyHours) { form.everyHours = false; form.everyCount = min(form.everyCount, 59) }
                }
                Stepper(value: $form.everyCount, in: 1...form.everyLimit) {
                    Text("Every \(form.everyCount) \(form.everyHours ? "hour" : "minute")\(form.everyCount == 1 ? "" : "s")")
                        .font(LK.Typography.headline)
                }
                LKFlow(spacing: 8, lineSpacing: 2) {
                    ForEach(form.everyHours ? [1, 2, 4, 6, 12, 24] : [5, 10, 15, 30, 45], id: \.self) { count in
                        LKChip(title: "\(count)", fill: LK.Canvas.page, selected: form.everyCount == count) { form.everyCount = count }
                            .accessibilityLabel("Every \(count) \(form.everyHours ? "hours" : "minutes")")
                    }
                }
            case .daily, .weekdays:
                timePicker
            case .days:
                weekdays
                timePicker
            case .monthly:
                LKMenuRow("On the", "calendar", value: ScheduleWords.ordinal(form.monthDay, locale: .current)) {
                    Picker("Day", selection: $form.monthDay) {
                        ForEach(1...28, id: \.self) { Text(ScheduleWords.ordinal($0, locale: .current)).tag($0) }
                    }
                }
                Divider()
                timePicker
            case .once:
                pickerRow("Day") { DatePicker("Day", selection: $form.onceAt, in: Date.now..., displayedComponents: .date) }
                pickerRow("Time") { DatePicker("Time", selection: $form.onceAt, in: Date.now..., displayedComponents: .hourAndMinute) }
            case .words:
                TextField(big ? "When" : "every monday 8am", text: $form.words, axis: .vertical)
                    .font(LK.Typography.headline)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($writing)
                Text("For example: every 2h, weekdays at 9am, in 30m")
                    .font(LK.Typography.footnote).foregroundStyle(.secondary)
            }
        }
        .tint(LK.Palette.accent)
        .lkSoftCard(padding: 16)
    }

    private var timePicker: some View {
        pickerRow("At") { DatePicker("At", selection: $form.time, displayedComponents: .hourAndMinute) }
    }

    /// The system's date pill never wraps, so with very large text it goes under its name and stops growing before it's wider than the card.
    private func pickerRow<Picker: View>(_ title: String, @ViewBuilder _ picker: () -> Picker) -> some View {
        LKHeadRow {
            Text(title).accessibilityHidden(true)
        } button: {
            picker().labelsHidden().dynamicTypeSize(...DynamicTypeSize.accessibility2)
        }
    }

    /// Circles with a letter; with very large text, the days' names on chips that wrap.
    @ViewBuilder
    private var weekdays: some View {
        let symbols = Calendar.current.shortWeekdaySymbols
        if big {
            LKFlow(spacing: 8, lineSpacing: 2) {
                ForEach(dayOrder, id: \.self) { day in
                    LKChip(title: symbols[day], fill: LK.Canvas.page, selected: form.days.contains(day)) { toggle(day) }
                        .accessibilityLabel(Calendar.current.weekdaySymbols[day])
                }
            }
        } else {
            HStack(spacing: 0) {
                ForEach(dayOrder, id: \.self) { day in
                    let on = form.days.contains(day)
                    Button { toggle(day) } label: {
                        Text(Calendar.current.veryShortWeekdaySymbols[day])
                            .font(LK.Typography.callout.weight(.semibold))
                            .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // stays inside its circle
                            .foregroundStyle(on ? LK.Palette.onAccent : .primary)
                            .frame(width: 38, height: 38)
                            .background(on ? AnyShapeStyle(LK.Palette.accent) : LK.Surface.inset, in: Circle())
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.lkPressable)
                    .accessibilityLabel(Calendar.current.weekdaySymbols[day])
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            .padding(.horizontal, -4)
        }
    }

    private func toggle(_ day: Int) {
        if form.days.remove(day) == nil { form.days.insert(day) }
    }

    /// The week as this phone starts it.
    private var dayOrder: [Int] {
        let first = Calendar.current.firstWeekday - 1
        return (0..<7).map { (first + $0) % 7 }
    }

    // MARK: - What Hermes understood

    @ViewBuilder
    private func previewCard(now: Date) -> some View {
        if form.scheduleText.isEmpty {
            if form.kind == .days { LKSectionNote("Choose at least one day.") }
        } else if let trouble = answer?.problem {
            HStack(alignment: .firstTextBaseline, spacing: LK.Spacing.sm) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(LK.Palette.warning).accessibilityHidden(true)
                Text(trouble).font(LK.Typography.subheadline)
            }
            .lkSoftCard(tint: LK.Palette.warning)
        } else {
            let choice = form.usesCron ? nil : form.choice
            let says = choice.map { ScheduleWords.describe($0) } ?? answer?.preview.map { ScheduleWords.describe($0.when) }
            let times = (answer?.preview?.next ?? []).compactMap(ScheduleWords.date(from:))
            VStack(alignment: .leading, spacing: LK.Spacing.sm) {
                Text(says ?? "Asking Hermes…").font(LK.Typography.headline)
                    .foregroundStyle(says == nil ? .secondary : .primary)
                ForEach(times, id: \.self) { date in
                    ViewThatFits(in: .horizontal) {
                        HStack { nextWhen(date, now); Spacer(); nextIn(date, now) }
                        VStack(alignment: .leading, spacing: 0) { nextWhen(date, now); nextIn(date, now) }
                    }
                    .accessibilityElement(children: .combine)
                }
                if answer?.preview != nil && times.isEmpty {
                    Text("That time has passed, so it wouldn't run.").font(LK.Typography.subheadline).foregroundStyle(.secondary)
                } else if answer == nil && says != nil {
                    Text("Working out the next times…").font(LK.Typography.subheadline).foregroundStyle(.secondary)
                }
            }
            .lkSoftCard(padding: 16, tint: LK.Palette.accent)
        }
    }

    private func nextWhen(_ date: Date, _ now: Date) -> some View {
        Text(ScheduleWords.dayAndTime(date, now: now)).font(LK.Typography.subheadline)
    }

    private func nextIn(_ date: Date, _ now: Date) -> some View {
        Text(ScheduleWords.distance(date, now: now)).font(LK.Typography.subheadline).foregroundStyle(.secondary)
    }

    /// What Hermes understands, a moment after the choice settles.
    private func ask(_ text: String) async {
        guard !text.isEmpty else { return }
        try? await Task.sleep(nanoseconds: 400_000_000)
        guard !Task.isCancelled else { return }
        do {
            let preview = try await gateway.previewSchedule(text)
            guard !Task.isCancelled else { return }
            heard = Heard(text: text, preview: preview)
        } catch let error as HostError where error.code == "INVALID_SCHEDULE" {
            heard = Heard(text: text, problem: "Hermes didn't understand that. Try: every 2h, weekdays at 9am, every monday 8am, in 30m, or a cron expression like 0 9 * * 1-5.",
                          refused: true)
        } catch {
            guard !Task.isCancelled else { return }
            heard = Heard(text: text, problem: "Couldn't check the next times: \(error.localizedDescription)")
        }
    }

    // MARK: - Advanced

    private var moreOptions: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { withAnimation(LK.Motion.respecting(reduceMotion, LK.Motion.snap)) { advanced.toggle() } } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Advanced").font(LK.Typography.headline).foregroundStyle(.primary)
                        if !advanced {
                            Text(form.advancedWords ?? "Where results go, how many runs, model, skills")
                                .font(LK.Typography.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                        }
                    }
                    Spacer()
                    Image(systemName: "chevron.down").rotationEffect(.degrees(advanced ? 180 : 0)).foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(advanced ? "Open" : "Folded")
            if advanced {
                Divider()
                LKMenuRow("Results", "tray.and.arrow.down", value: ScheduleWords.destination(form.deliver)) {
                    Button("Lekora chat") { form.deliver = "lekora" }
                    Button("Kept on the instance") { form.deliver = "local" }
                    if let job, ScheduleForm.destination(of: job) != "lekora", job.deliver != "local" {
                        Button(ScheduleWords.destination(job.deliver)) { form.deliver = job.deliver }
                    }
                }
                Divider()
                if !form.isOnce {
                    LKToggleRow("Stop after some runs", "number", words: form.limited ? nil : "It goes on until you stop it.", isOn: $form.limited)
                    if form.limited {
                        Stepper(form.times == 1 ? "1 run" : "\(form.times) runs", value: $form.times, in: 1...max(1000, form.times))
                            .padding(.bottom, 10)
                    }
                    Divider()
                }
                LKFactRow("Skills", "sparkles", value: form.skills.isEmpty ? "None extra" : form.skills.count <= 2
                          ? form.skills.joined(separator: ", ") : "\(form.skills.count)") { writing = false; choosingSkills = true }
                    .disabled(agent.isEmpty)
                Divider()
                LKFactRow("Model", "cpu", value: form.model.isEmpty ? "The agent's own" : TaskModelChoice(model: form.model, provider: "").name) {
                    writing = false
                    choosingModel = true
                }
                Divider()
                typed("Cron expression", "terminal", big ? "None" : "0 9 * * 1-5", $form.cron)
            }
        }
        .tint(LK.Palette.accent)
        .lkSoftCard(padding: 14)
    }

    private func typed(_ title: String, _ symbol: String, _ prompt: String, _ text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: LK.Spacing.md) {
                Image(systemName: symbol).foregroundStyle(LK.Palette.accent).frame(minWidth: 24)
                Text(title)
            }
            .accessibilityHidden(true)
            TextField(title, text: text, prompt: Text(prompt), axis: .vertical)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($writing)
                .font(LK.Typography.code)
                .frame(minHeight: 32)
                .accessibilityLabel(title)
        }
        .padding(.vertical, 10)
    }

    // MARK: - Drafting and saving

    private func draft(_ scroll: ScrollViewProxy) {
        guard canDraft else { return }
        writing = false
        drafting = true
        Task {
            defer { drafting = false }
            do {
                let got = try await gateway.draftSchedule(wish, for: agent)
                form.prompt = got.prompt
                form.name = got.name ?? ""
                form.cron = ""
                form.show(got.preview.when, text: got.schedule)
                drafted = true
                withAnimation(LK.Motion.respecting(reduceMotion, LK.Motion.panel)) { scroll.scrollTo("what", anchor: .top) }
            } catch {
                problem = ("Couldn't Draft It", error.localizedDescription)
            }
        }
    }

    private func save() {
        guard canSave else { return }
        writing = false
        saving = true
        Task {
            defer { saving = false }
            do {
                if var opened {
                    guard sent != nil || !form.changes(from: opened).isEmpty else { return dismiss() }
                    // As it is now: only your changes are sent, and one made elsewhere to the same thing asks first.
                    guard let now = try await gateway.schedules(for: opened.profile_id).first(where: { $0.id == opened.id }) else {
                        return problem = ("Couldn't Save It", "This cron job isn't there any more. It was deleted, or Hermes took it away once it was done.")
                    }
                    var mine = form
                    // Your own save got there, though its reply was lost: not someone else's change.
                    if let last = sent, let since = mine.since(last, opened: opened, now: now) {
                        mine = since
                        opened = now
                        form = since
                        self.opened = now
                        sent = nil
                    }
                    let clashes = mine.clashes(opened: opened, now: now)
                    guard clashes.isEmpty else { return clash = Clash(now: now, clashes: clashes) }
                    let changes = mine.changes(from: opened)
                    if changes.isEmpty {
                        saved(now)
                    } else {
                        sent = mine
                        saved(try await gateway.updateSchedule(opened.id, changes, for: opened.profile_id))
                    }
                } else {
                    saved(try await adding.add(form.made(), for: agent, on: gateway))
                }
                dismiss()
            } catch {
                unsure = isNew && adding.unsure
                if unsure { return }  // said above the button
                let lost = !isNew && OneAdd.replyLost(error)
                let why = lost ? "The connection dropped, so it may not be saved yet. Your changes are still here: tap Save again."
                    : error.localizedDescription
                problem = (isNew ? "Couldn't Add It" : "Couldn't Save It", why)
            }
        }
    }
}
