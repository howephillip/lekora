import SwiftUI

/// One cron job (docs/scheduler.md): when it runs next, what you can do with it, what went wrong, what the
/// agent is asked, where results go, and its history, each run readable.
struct ScheduleDetailView: View {
    @ObservedObject var gateway: GatewayClient
    @State var job: ScheduleJob
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    @State private var runs: [ScheduleRun]?
    @State private var runsFailure: String?
    @State private var allRuns = false
    @State private var next: [Date] = []
    @State private var editing: Editing?
    @State private var confirmingDelete = false
    /// What's going on now ("run", "pause", …): the buttons wait.
    @State private var busy: String?
    @State private var problem: String?
    @State private var toast: LKToast?
    @State private var changes = 0
    /// Deleted elsewhere, or done and taken away by Hermes.
    @State private var gone = false

    /// Which part of the editor opens.
    private enum Editing: String, Identifiable {
        case all, advanced
        var id: String { rawValue }
    }

    /// What the next times are for.
    private struct Shown: Equatable { let job: ScheduleJob; let online: Bool }

    private var failed: Bool { ScheduleList.health(job) != .fine }

    var body: some View {
        page
            .navigationTitle("Cron Job")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if !gone {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Edit") { editing = .all }.disabled(!job.canEdit)
                    }
                }
            }
            .sheet(item: $editing) { part in
                ScheduleEditorView(gateway: gateway, job: job, profileId: job.profile_id, startsAdvanced: part == .advanced) { saved in
                    job = saved
                    changes += 1
                    say("Saved")
                }
            }
            .alert("Couldn't Do That", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(problem ?? "")
            }
            .sensoryFeedback(.success, trigger: changes)
            .lkToast($toast)
            .task(id: Shown(job: job, online: gateway.isOnline)) { if gateway.isOnline || next.isEmpty { await loadNext() } }
            // Again when the connection is back: what's shown may be old by then.
            .task(id: gateway.isOnline) {
                if runs == nil && runsFailure == nil { await loadRuns() } else if gateway.isOnline { await reload(quietly: true) }
            }
            .task(id: gateway.schedulesChanges) {
                guard runs != nil || runsFailure != nil,
                      gateway.lastSchedulesChange == nil || gateway.lastSchedulesChange == job.profile_id else { return }
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
                await reload()
            }
    }

    @ViewBuilder
    private var page: some View {
        if gone {
            LKPage {
                LKEmpty("It Isn't There Any More", "“\(job.title)” was deleted, or Hermes took it away once it was done.",
                        symbol: "calendar.badge.minus", button: "Back") { dismiss() }
            }
        } else {
            LKPage {
                header
                TimelineView(.everyMinute) { context in whenCard(now: context.date) }
                actions
                if failed { TimelineView(.everyMinute) { context in troubleCard(now: context.date) } }
                askedCard
                factsCard
                history
                LKSecondaryButton("Delete Cron Job…", systemImage: "trash", role: .destructive) { confirmingDelete = true }
                    .disabled(busy != nil)
                    // On the button, so the question points at it.
                    .confirmationDialog("Delete this cron job?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                        Button("Delete", role: .destructive) { delete() }
                    } message: {
                        Text("Hermes stops running it. Results it already sent stay where they are.")
                    }
                    .padding(.top, LK.Spacing.lg)
            }
            .animation(LK.Motion.respecting(reduceMotion, LK.Motion.appear), value: job)
            .refreshable { await reload() }
        }
    }

    // MARK: - The top

    private var header: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: LK.Spacing.md))
            : AnyLayout(HStackLayout(alignment: .center, spacing: LK.Spacing.lg))
        return layout {
            LKAgentAvatar(id: job.profile_id, palette: gateway.avatarPalettes[job.profile_id], size: 60, working: isRunning)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(job.title)
                    .font(LK.Typography.title)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .accessibilityAddTraits(.isHeader)
                LKFlow(spacing: 8, lineSpacing: 6) {
                    if job.isFinished {
                        LKTag("Finished", symbol: "checkmark.circle", tint: LK.Palette.success)
                    } else if job.isPaused {
                        LKTag("Paused", symbol: "pause.fill")
                    }
                    if failed { LKTag("Needs a Look", symbol: "exclamationmark.triangle.fill", tint: LK.Palette.danger) }
                    Text(gateway.agentName(job.profile_id)).font(LK.Typography.subheadline).foregroundStyle(.secondary)
                }
                if isRunning {
                    HStack(spacing: LK.Spacing.sm) { LKTypingDots(); Text("Running now") }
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

    private var isRunning: Bool { runs?.first?.status == "running" }

    /// The next time, big; how often; and the times after it.
    private func whenCard(now: Date) -> some View {
        let once = job.schedule.kind == "once"
        let first = next.first ?? job.nextRun
        let due = first.map { ScheduleWords.isDue($0, now: now) } ?? false
        return VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            VStack(alignment: .leading, spacing: 2) {
                if job.canRun {
                    Text("Next Run").font(LK.Typography.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    Text(first.map { due ? "Due now" : ScheduleWords.dayAndTime($0, now: now) } ?? "No time yet")
                        .font(.system(.title, design: .rounded).weight(.bold))
                        .foregroundStyle(due ? LK.Palette.accent : .primary)
                    if let first {
                        Text(due ? "Hermes starts it within a minute." : ScheduleWords.distance(first, now: now))
                            .font(LK.Typography.body).foregroundStyle(.secondary)
                    }
                } else {
                    Text(job.isFinished ? "Finished" : "Paused").font(.system(.title, design: .rounded).weight(.bold))
                    Text(job.isFinished ? "It has no more runs." : "It doesn't run until you resume it.")
                        .font(LK.Typography.body).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            Divider()
            HStack(alignment: .firstTextBaseline, spacing: LK.Spacing.sm) {
                Image(systemName: once ? "1.circle" : "repeat").foregroundStyle(LK.Palette.accent).accessibilityHidden(true)
                Text(once && job.canRun ? "Runs once" : ScheduleWords.describe(job.schedule)).font(LK.Typography.headline)
            }
            if job.canRun, next.count > 1 {
                Text("After that: " + next.dropFirst().map { ScheduleWords.dayAndTime($0, now: now) }.joined(separator: ", "))
                    .font(LK.Typography.subheadline).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .lkSoftCard(padding: 16)
    }

    private var actions: some View {
        LKFlow(spacing: 8, lineSpacing: 2) {
            if job.canRun {
                LKPillButton(busy == "run" ? "Starting…" : "Run Now", systemImage: "play.fill", filled: true) { act("run") }
                LKPillButton(busy == "pause" ? "Pausing…" : "Pause", systemImage: "pause.fill") { act("pause") }
            } else if job.isPaused {
                LKPillButton(busy == "resume" ? "Resuming…" : "Resume", systemImage: "play.fill", filled: !job.isFinished) { act("resume") }
            }
        }
        .disabled(busy != nil)
        .padding(.horizontal, 4)
    }

    private func troubleCard(now: Date) -> some View {
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            HStack(alignment: .firstTextBaseline, spacing: LK.Spacing.sm) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(LK.Palette.danger).accessibilityHidden(true)
                Text(ScheduleList.health(job) == .undelivered ? "The Result Didn't Arrive" : "The Last Run Failed").font(LK.Typography.headline)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            if let when = job.lastRun {
                Text(ScheduleWords.dayAndTime(when, now: now)).font(LK.Typography.subheadline).foregroundStyle(.secondary)
            }
            Text(job.last_error ?? "Hermes didn't say why. The run in the history below may.")
                .font(LK.Typography.callout).textSelection(.enabled)
        }
        .lkSoftCard(padding: 16, tint: LK.Palette.danger)
    }

    // MARK: - What it does

    private var askedCard: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            Text("What the Agent Is Asked").font(LK.Typography.headline).accessibilityAddTraits(.isHeader)
            if !job.prompt.isEmpty { ScheduleLongText(text: job.prompt) }
            if job.script {
                Text(job.prompt.isEmpty ? "Nothing: it runs a script on the Hermes instance." : "It runs a script on the Hermes instance too.")
                    .font(job.prompt.isEmpty ? LK.Typography.body : LK.Typography.footnote).foregroundStyle(.secondary)
            } else if job.prompt.isEmpty {
                Text("Nothing").foregroundStyle(.secondary)
            }
        }
        .lkSoftCard(padding: 16)
    }

    private var factsCard: some View {
        LKRowsCard {
            fact("Results", "tray.and.arrow.down", ScheduleWords.destination(job.deliver))
            if let times = job.repeat.times, job.schedule.kind != "once" {
                fact("Runs", "number", "\(job.repeat.completed) of \(times)")
            }
            fact("Model", "cpu", job.model.map { $0.split(separator: "/").last.map(String.init) ?? $0 } ?? "The agent's own")
            fact("Skills", "sparkles", job.skills.isEmpty ? "None extra" : job.skills.count <= 2 ? job.skills.joined(separator: ", ") : "\(job.skills.count)")
        }
        .disabled(!job.canEdit)
    }

    private func fact(_ title: String, _ symbol: String, _ value: String) -> some View {
        LKFactRow(title, symbol, value: value) { editing = .advanced }
            .accessibilityHint("Changes it")
    }

    // MARK: - History

    @ViewBuilder
    private var history: some View {
        LKSectionTitle("History")
        if let runs, !runs.isEmpty {
            TimelineView(.everyMinute) { context in
                VStack(spacing: LK.Spacing.sm) {
                    ForEach(allRuns ? runs : Array(runs.prefix(5))) { run in
                        NavigationLink {
                            ScheduleRunView(gateway: gateway, job: job, run: run)
                        } label: {
                            ScheduleRunCard(run: run, now: context.date)
                        }
                        .buttonStyle(.lkPressable)
                    }
                }
            }
            if runs.count > 5 {
                LKPillButton(allRuns ? "Show Fewer" : "Show All \(runs.count)") {
                    withAnimation(LK.Motion.respecting(reduceMotion, LK.Motion.snap)) { allRuns.toggle() }
                }
            }
        } else if let runsFailure {
            VStack(alignment: .leading, spacing: LK.Spacing.xs) {
                Text("The history didn't load. \(runsFailure)").font(LK.Typography.subheadline).foregroundStyle(.secondary)
                LKPillButton("Try Again", systemImage: "arrow.clockwise") { Task { await loadRuns() } }
            }
            .lkSoftCard(padding: 16)
        } else if runs != nil {
            Text("It hasn't run yet.").font(LK.Typography.subheadline).foregroundStyle(.secondary).lkSoftCard(padding: 16)
        } else {
            ProgressView().frame(maxWidth: .infinity).padding(LK.Spacing.lg)
        }
    }

    // MARK: - Changes

    private func act(_ action: String) {
        guard busy == nil else { return }
        busy = action
        Task {
            defer { busy = nil }
            do {
                job = try await gateway.scheduleAction(action, job.id, for: job.profile_id)
                changes += 1
                switch action {
                case "run": say(ScheduleWords.runNowWords(job.deliver))
                case "pause": say("Paused") { act("resume") }
                default: say(job.nextRun.map { "Resumed. Next run: \(ScheduleWords.dayAndTime($0))" } ?? "Resumed")
                }
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    private func say(_ text: String, undo: (() -> Void)? = nil) {
        toast = LKToast(text: text, undo: undo.map { action in { toast = nil; action() } })
    }

    private func delete() {
        busy = "delete"
        Task {
            do {
                try await gateway.deleteSchedule(job.id, for: job.profile_id)
                dismiss()  // (still busy: its own change notice mustn't show "gone" on the way out)
            } catch {
                busy = nil
                problem = error.localizedDescription
            }
        }
    }

    /// `quietly`: nobody asked, so a failure isn't worth a message.
    private func reload(quietly: Bool = false) async {
        guard busy != "delete" else { return }
        do {
            let all = try await gateway.schedules(for: job.profile_id)
            guard busy != "delete" else { return }
            guard let fresh = all.first(where: { $0.id == job.id }) else { gone = true; return }
            job = fresh
        } catch {
            if !Task.isCancelled, !quietly { say("Couldn't refresh: \(error.localizedDescription)") }
        }
        await loadRuns()
    }

    private func loadRuns() async {
        do {
            runs = try await gateway.scheduleRuns(job.id, for: job.profile_id)
            runsFailure = nil
        } catch {
            if !Task.isCancelled, runs == nil { runsFailure = error.localizedDescription }
        }
    }

    /// The next times, as Hermes reckons them.
    private func loadNext() async {
        let first = job.nextRun
        var preview: [Date] = []
        if job.schedule.kind == "cron", job.canRun {
            preview = ((try? await gateway.previewSchedule(ScheduleWords.text(for: job.schedule)))?.next ?? [])
                .compactMap(ScheduleWords.date(from:))
        }
        guard !Task.isCancelled else { return }
        next = ScheduleWords.nextTimes(job.schedule, first: first, preview: preview)
    }
}

/// What one run produced.
struct ScheduleRunView: View {
    @ObservedObject var gateway: GatewayClient
    let job: ScheduleJob
    let run: ScheduleRun
    @State private var text: String?
    @State private var failure: String?

    var body: some View {
        LKPage {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: LK.Spacing.sm) {
                    Image(systemName: run.symbol).foregroundStyle(run.tint).accessibilityHidden(true)
                    Text(run.outcome)
                }
                .font(LK.Typography.title)
                Text(run.moment()).font(LK.Typography.subheadline).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 4)
            .padding(.top, LK.Spacing.sm)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            if let text {
                Group {
                    if text.isEmpty {
                        Text(run.status == "running" ? "What it makes shows here once it's done." : "Nothing was kept from this run.")
                            .foregroundStyle(.secondary)
                    } else {
                        Text(LKMessageBubble.markdown(text)).textSelection(.enabled)
                    }
                }
                .lkSoftCard(padding: 16)
            } else if let failure {
                LKEmpty.failed("Couldn't Load It", failure) { Task { await load() } }
            } else {
                LKLoading()
            }
        }
        .navigationTitle(job.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if let text, !text.isEmpty {
                ToolbarItem(placement: .primaryAction) { ShareLink(item: text) }
            }
        }
        .task { await load() }
    }

    private func load() async {
        failure = nil
        do {
            text = try await gateway.scheduleOutput(job.id, run: run.id, for: job.profile_id)
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }
}
