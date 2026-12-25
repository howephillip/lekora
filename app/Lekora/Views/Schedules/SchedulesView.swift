import SwiftUI

/// Cron Jobs (docs/scheduler.md): what agents do on their own, as Hermes' cron jobs, by what matters now:
/// what needs a look, what's coming up, what's paused, what's finished. Every agent's, or one agent's (from
/// its Chat Settings).
struct SchedulesView: View {
    @ObservedObject var gateway: GatewayClient
    /// nil: every agent's.
    var profileId: String?

    @State private var jobs: [ScheduleJob]?
    @State private var failure: String?
    @State private var query = ""
    /// Only this agent's (the circles at the top).
    @State private var picked: String?
    @State private var opened: ScheduleJob?
    @State private var editing: ScheduleJob?
    @State private var creating = false
    /// The job being asked about (its `key`).
    @State private var deleting: String?
    @State private var problem: String?
    @State private var toast: LKToast?
    @State private var changes = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    private var connected: Bool {
        if case .connected = gateway.state { return true }
        return false
    }
    private var words: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var shown: [ScheduleJob] {
        (jobs ?? []).filter { job in
            (picked == nil || job.profile_id == picked) && ScheduleList.matches(job, words, agent: gateway.agentName(job.profile_id))
        }
    }

    var body: some View {
        content
            .background(LK.Canvas.page.ignoresSafeArea())
            .navigationTitle("Cron Jobs")
            .navigationSubtitle(profileId.map { gateway.agentName($0) } ?? gateway.savedHost?.instanceName ?? "")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .navigationDestination(isPresented: Binding(get: { opened != nil }, set: { if !$0 { opened = nil } })) {
                if let opened { ScheduleDetailView(gateway: gateway, job: opened) }
            }
            .sheet(isPresented: $creating) {
                ScheduleEditorView(gateway: gateway, job: nil, profileId: profileId, startsFor: picked) { job in
                    changes += 1
                    say(job.nextRun.map { "Added. First run: \(ScheduleWords.dayAndTime($0))" } ?? "Added")
                    Task { await load() }
                }
            }
            .sheet(item: $editing) { job in
                ScheduleEditorView(gateway: gateway, job: job, profileId: job.profile_id) { saved in
                    changes += 1
                    put(saved)
                    say("Saved")
                }
            }
            .task(id: connected) { await load() }
            // Changed elsewhere (a run finishing, an agent, another phone): a moment later, load again.
            .task(id: gateway.schedulesChanges) {
                guard jobs != nil else { return }
                if let profileId, let changed = gateway.lastSchedulesChange, changed != profileId { return }
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
                await load()
            }
            .alert("Couldn't Do That", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(problem ?? "")
            }
            .sensoryFeedback(.success, trigger: changes)
            .lkToast($toast, above: 100)
    }

    // MARK: - The page

    @ViewBuilder
    private var content: some View {
        if let jobs {
            ZStack(alignment: .bottomTrailing) {
                if jobs.isEmpty {
                    LKPage(bottom: 96) {
                        LKEmpty("No Cron Jobs Yet",
                                "Ask an agent to do something on a schedule, like a morning summary or a weekly check-in. The result comes to its chat.",
                                symbol: "calendar.badge.clock", button: connected ? "New Cron Job" : nil) { creating = true }
                    }
                    .refreshable { await load() }
                } else {
                    VStack(spacing: 0) {
                        LKSearchField("Search cron jobs", text: $query)
                            .padding(.horizontal, LK.Spacing.lg)
                            .padding(.bottom, LK.Spacing.sm)
                        // "In 11 hours", "Today" and "Due now" stay right while the page is open.
                        TimelineView(.everyMinute) { context in list(jobs, now: context.date) }
                    }
                }
                LKComposeButton("New Cron Job", symbol: "plus") { creating = true }
                    .disabled(!connected || gateway.profiles.isEmpty)
                    .opacity(connected ? 1 : 0.5)
                    .padding(LK.Spacing.xl)
            }
        } else {
            LKPage {
                if !connected {
                    LKEmpty.notConnected("Your list of cron jobs is", gateway.savedHost?.instanceName)
                } else if let failure {
                    LKEmpty.failed("Couldn't Load Cron Jobs", failure) { Task { self.failure = nil; await load() } }
                } else {
                    LKLoading()
                }
            }
        }
    }

    // A `List` for its swipe actions (owner, 2026-11-17), dressed as the other pages' cards.
    private func list(_ jobs: [ScheduleJob], now: Date) -> some View {
        let sections = ScheduleList.sections(shown, now: now)
        return List {
            if profileId == nil && gateway.profiles.count > 1 {
                LKAgentFilter(gateway: gateway, counts: Dictionary(grouping: jobs, by: \.profile_id).mapValues(\.count),
                              unit: "cron jobs", picked: $picked)
                    .scheduleRow()
            }
            if sections.isEmpty {
                LKEmpty(words.isEmpty ? "Nothing Here" : "No cron jobs with “\(words)”",
                        words.isEmpty ? "\(picked.map { gateway.agentName($0) } ?? "This agent") has no cron jobs."
                            : "Lekora looks in names, what the agent is asked, when it runs and whose it is.",
                        symbol: words.isEmpty ? "calendar.badge.clock" : "magnifyingglass")
                    .scheduleRow()
            }
            part("Needs a Look", sections.needsLook, now: now)
            if !sections.comingUp.isEmpty {
                LKSectionTitle("Coming Up", count: sections.comingUpCount).scheduleRow()
                ForEach(sections.comingUp) { day in
                    LKDayHeader(day.title).scheduleRow()
                    ForEach(day.jobs, id: \.key) { card($0, now: now, underItsDay: true) }
                }
            }
            part("Paused", sections.paused, now: now)
            part("Finished", sections.finished, now: now)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 1)
        .contentMargins(.bottom, 96, for: .scrollContent)  // room for the New Cron Job button
        .scrollDismissesKeyboard(.immediately)
        .animation(LK.Motion.respecting(reduceMotion, LK.Motion.appear), value: sections)
        .refreshable { await load() }
    }

    @ViewBuilder
    private func part(_ title: String, _ jobs: [ScheduleJob], now: Date) -> some View {
        if !jobs.isEmpty {
            LKSectionTitle(title, count: jobs.count).scheduleRow()
            ForEach(jobs, id: \.key) { card($0, now: now) }
        }
    }

    private func card(_ job: ScheduleJob, now: Date, underItsDay: Bool = false) -> some View {
        let place = ScheduleList.place(job)
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                LKKeyboard.dismiss()
                opened = job
            } label: {
                ScheduleCard(job: job, agentName: profileId == nil && gateway.profiles.count > 1 ? gateway.agentName(job.profile_id) : nil,
                             palette: gateway.avatarPalettes[job.profile_id], query: words, now: now, underItsDay: underItsDay)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.lkPressable)
            .accessibilityHint("Opens it")
            Group {
                if place == .needsLook {
                    LKFlow(spacing: 8, lineSpacing: 2) {
                        if job.canRun { LKPillButton("Run Now", systemImage: "play.fill", filled: true) { run(job) } }
                        if job.canEdit { LKPillButton("Edit") { editing = job } }
                        if job.canRun { LKPillButton("Pause", systemImage: "pause.fill") { pause(job) } }
                    }
                } else if place == .paused {
                    LKPillButton("Resume", systemImage: "play.fill") { resume(job) }
                }
            }
            .padding(.leading, typeSize.isAccessibilitySize ? 0 : 52)  // under the words
        }
        .lkSoftCard(tint: place == .needsLook ? LK.Palette.danger : nil)
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous))
        .contextMenu { quickActions(job) }
        // On the card itself, so the question points at the job it's about.
        .confirmationDialog("Delete this cron job?", isPresented: Binding(get: { deleting == job.key }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            Button("Delete", role: .destructive) { delete(job) }
        } message: {
            Text("Hermes stops running “\(job.title)”. Results it already sent stay where they are.")
        }
        .scheduleRow()
        // Like Messages (owner, 2026-11-17): swipe left for Delete (asked first) and Run Now.
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            // Not `.destructive`: that takes the row away before the question is answered.
            Button { deleting = job.key } label: { Label("Delete…", systemImage: "trash") }
                .tint(LK.Palette.danger)
            if job.canRun {
                Button { run(job) } label: { Label("Run Now", systemImage: "play.fill") }
                    .tint(LK.Palette.accent)
            }
        }
    }

    @ViewBuilder
    private func quickActions(_ job: ScheduleJob) -> some View {
        if job.canRun {
            Button("Run Now", systemImage: "play") { run(job) }
            Button("Pause", systemImage: "pause") { pause(job) }
        } else if !job.isFinished {
            Button("Resume", systemImage: "play") { resume(job) }
        }
        if job.canEdit { Button("Edit", systemImage: "pencil") { editing = job } }
        Section { Button("Delete…", systemImage: "trash", role: .destructive) { deleting = job.key } }
    }

    // MARK: - Changes

    private func act(_ action: String, _ job: ScheduleJob, then: @escaping (ScheduleJob) -> Void) {
        Task {
            do {
                let now = try await gateway.scheduleAction(action, job.id, for: job.profile_id)
                changes += 1
                put(now)
                then(now)
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    private func run(_ job: ScheduleJob) {
        act("run", job) { _ in say(ScheduleWords.runNowWords(job.deliver)) }
    }

    private func pause(_ job: ScheduleJob) {
        act("pause", job) { now in say("Paused “\(job.title)”") { resume(now) } }
    }

    private func resume(_ job: ScheduleJob) {
        act("resume", job) { now in
            say(now.nextRun.map { "Resumed. Next run: \(ScheduleWords.dayAndTime($0))" } ?? "Resumed") { pause(now) }
        }
    }

    private func delete(_ job: ScheduleJob) {
        deleting = nil
        Task {
            do {
                try await gateway.deleteSchedule(job.id, for: job.profile_id)
                // Only once it's really gone: until then the card stays, also under the closing question.
                jobs?.removeAll { $0.key == job.key }
                changes += 1
                say("Deleted")
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    /// Shows a change straight away, before the list loads again.
    private func put(_ job: ScheduleJob) {
        if let index = jobs?.firstIndex(where: { $0.key == job.key }) { jobs?[index] = job }
    }

    private func say(_ text: String, undo: (() -> Void)? = nil) {
        toast = LKToast(text: text, undo: undo.map { action in { toast = nil; action() } })
    }

    private func load() async {
        guard connected else { return }
        do {
            jobs = try await gateway.schedules(for: profileId)
            failure = nil
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            if jobs == nil { failure = error.localizedDescription } else { say("Couldn't refresh: \(error.localizedDescription)") }
        }
    }
}

private extension View {
    /// A row of the `List` that looks like the other pages: the card alone on the canvas.
    func scheduleRow() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, LK.Spacing.lg)
            .padding(.vertical, LK.Spacing.md / 2)
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }
}
