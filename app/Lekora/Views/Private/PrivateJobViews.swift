import SwiftUI

// A private project's jobs: one row on the project's page, which opens the list, and a page for each job.
// Nothing here is saved; it all goes when Private locks.

/// "Jobs" on a private project's page. Not there when the instance can't run private jobs.
struct PrivateJobsRow: View {
    @ObservedObject var model: PrivateJobModel
    @ObservedObject var client: PrivateClient
    let host: PrivateHost
    let projectId: String

    @State private var open = false

    private var jobs: [PrivateJob] { model.jobs(in: Set(client.chats(in: projectId).map(\.chat_id))) }

    var body: some View {
        if client.capabilities.contains(PrivateJobModel.capability) {
            Button { open = true } label: {
                HStack(spacing: LK.Spacing.md) {
                    Image(systemName: "clock.arrow.circlepath")
                        .foregroundStyle(LK.Palette.accent)
                        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                        .frame(width: 40, height: 40)
                        .background(LK.Palette.accent.opacity(0.14),
                                    in: RoundedRectangle(cornerRadius: LK.Radius.small, style: .continuous))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Jobs").font(LK.Typography.body.weight(.semibold))
                        Text(model.loaded ? PrivateJobWords.summary(jobs) : "Later, or on a schedule")
                            .font(LK.Typography.caption).foregroundStyle(.secondary)
                    }
                    .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(LK.Typography.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .lkSoftCard(padding: 12)
                .accessibilityElement(children: .combine)
            }
            .buttonStyle(.lkPressable)
            .task { try? await model.load() }  // the list itself says so when it can't
            .sheet(isPresented: $open) {
                PrivateJobsSheet(model: model, client: client, host: host, projectId: projectId)
            }
        }
    }
}

struct PrivateJobsSheet: View {
    @ObservedObject var model: PrivateJobModel
    @ObservedObject var client: PrivateClient
    let host: PrivateHost
    let projectId: String

    @Environment(\.dismiss) private var dismiss
    @State private var path: [String] = []
    @State private var making = false
    @State private var deleting: PrivateJob?
    @State private var failure: String?
    @State private var toast: LKToast?

    /// The project's chats, whose jobs are listed here.
    private var chats: [PrivateChat] { client.chats(in: projectId) }
    private var jobs: [PrivateJob] { model.jobs(in: Set(chats.map(\.chat_id))) }

    var body: some View {
        NavigationStack(path: $path) {
            LKPage(spacing: LK.Spacing.md) {
                if !model.loaded {
                    if let failure {
                        LKEmpty.failed("Couldn’t Load the Jobs", failure) { Task { await load() } }
                    } else {
                        LKLoading()
                    }
                } else if jobs.isEmpty {
                    LKEmpty("No Jobs Yet", client.jobChats(in: projectId).isEmpty
                            ? "A job reports back into a chat. Start a chat in this project first."
                            : "An agent can do something later, on a schedule, or right now while you do something else.",
                            symbol: "clock.arrow.circlepath")
                } else {
                    TimelineView(.everyMinute) { context in
                        VStack(spacing: LK.Spacing.md) {
                            ForEach(PrivateJobWords.ordered(jobs, now: context.date)) { job in
                                row(job, now: context.date)
                            }
                        }
                    }
                }
                LKSectionNote(PrivateJobWords.afterRestart)
            }
            .refreshable { await load() }
            .lkBottomBar {
                LKPrimaryButton("New Job", systemImage: "plus") { making = true }
                    .disabled(client.jobChats(in: projectId).isEmpty || !model.loaded)
            }
            .lkToast($toast, above: 84)
            .navigationTitle("Jobs")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
            .navigationDestination(for: String.self) { id in
                PrivateJobPage(model: model, client: client, host: host, jobId: id)
            }
            .confirmationDialog("Delete this job?",
                                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                                titleVisibility: .visible, presenting: deleting) { job in
                Button("Delete Job", role: .destructive) { act { try await model.delete(job.id) } }
            } message: { _ in
                Text("It won’t run again. What it already reported stays in its chat.")
            }
        }
        .sheet(isPresented: $making) {
            PrivateJobEditor(model: model, client: client, host: host, projectId: projectId) { job in
                path = [job.id]
            }
        }
        .task { await load() }
        .privateTyping()
    }

    private func row(_ job: PrivateJob, now: Date) -> some View {
        Button { path.append(job.id) } label: {
            PrivateJobCard(job: job, agent: host.name(job.profile_id), palette: host.palette(job.profile_id), now: now)
        }
        .buttonStyle(.lkPressable)
        .contextMenu {
            if PrivateJobWords.canStop(job) {
                Button("Stop", systemImage: "stop.circle") { act { try await model.stop(job.id) } }
            } else {
                Button("Run Now", systemImage: "play") { act { try await model.run(job.id) } }
            }
            Button("Delete…", systemImage: "trash", role: .destructive) { deleting = job }
        }
    }

    private func act(_ work: @escaping () async throws -> Void) {
        Task {
            do { try await work() } catch { toast = LKToast(text: PrivateWords.reason(error)) }
        }
    }

    private func load() async {
        failure = nil
        do {
            try await model.load()
        } catch {
            guard !Task.isCancelled else { return }
            if model.loaded {
                toast = LKToast(text: "Couldn’t refresh: \(PrivateWords.reason(error))")
            } else {
                failure = PrivateWords.reason(error)
            }
        }
    }
}

extension PrivateJobWords.Tone {
    var color: Color? {
        switch self {
        case .running: return LK.Palette.accent
        case .good: return LK.Palette.success
        case .bad: return LK.Palette.danger
        case .quiet: return nil
        }
    }
}

/// How it stands: a symbol and a few words.
struct PrivateJobStatusLine: View {
    let status: PrivateJobWords.Status

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: status.symbol)
                .imageScale(.small)
                .foregroundStyle(status.tone.color.map(AnyShapeStyle.init) ?? AnyShapeStyle(.secondary))
                .accessibilityHidden(true)
            Text(status.words).foregroundStyle(.secondary)
        }
        .font(LK.Typography.caption)
    }
}

struct PrivateJobCard: View {
    let job: PrivateJob
    let agent: String
    let palette: Int?
    let now: Date
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(alignment: .top, spacing: LK.Spacing.md) {
            if !typeSize.isAccessibilitySize {
                LKAgentAvatar(id: job.profile_id, palette: palette, size: 40).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(PrivateJobWords.title(job))
                    .font(LK.Typography.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(3)
                Text(PrivateJobWords.schedule(job)).font(LK.Typography.subheadline).foregroundStyle(.secondary)
                PrivateJobStatusLine(status: PrivateJobWords.status(job, now: now))
                if let trouble = PrivateJobWords.trouble(job) {
                    PrivateJobStatusLine(status: .init(words: trouble, symbol: "exclamationmark.triangle.fill", tone: .bad))
                }
                Text(agent).font(LK.Typography.caption).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
        }
        .lkSoftCard()
        .accessibilityElement(children: .combine)
    }
}

/// As `ScheduleLongText`, but not selectable: private words don't go to the clipboard.
private struct PrivateLongText: View {
    let text: String
    let lines: Int
    @State private var open = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var long: Bool {
        text.count > lines * 55 || text.split(separator: "\n", omittingEmptySubsequences: false).count > lines
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(LKMessageBubble.markdown(text.trimmingCharacters(in: .whitespacesAndNewlines)))
                .lineLimit(long && !open ? lines : nil)
                .frame(maxWidth: .infinity, alignment: .leading)
            if long {
                Button {
                    withAnimation(LK.Motion.respecting(reduceMotion, LK.Motion.snap)) { open.toggle() }
                } label: {
                    Text(open ? "Show Less" : "Show More")
                        .font(LK.Typography.subheadline.weight(.semibold))
                        .foregroundStyle(LK.Palette.accent)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, -10)
            }
        }
    }
}

/// One job: what it does, when, and what it has reported.
struct PrivateJobPage: View {
    @ObservedObject var model: PrivateJobModel
    @ObservedObject var client: PrivateClient
    let host: PrivateHost
    let jobId: String

    @Environment(\.dismiss) private var dismiss
    @State private var confirmingDelete = false
    @State private var readFailure: String?
    @State private var reading = false
    @State private var toast: LKToast?

    private var job: PrivateJob? { model.job(jobId) }
    private var busy: Bool { model.sending[jobId] != nil }
    private var results: [PrivateJobResult] { model.results[jobId] ?? [] }
    private var gone: Bool { model.loaded && job == nil }

    var body: some View {
        LKPage(spacing: LK.Spacing.md) {
            if let job {
                header(job)
                // With no name, a short job's title already says all of it.
                if PrivateJobWords.title(job) != job.prompt.trimmingCharacters(in: .whitespacesAndNewlines) {
                    PrivateLongText(text: job.prompt, lines: 6)
                        .lkSoftCard()
                }
                actions(job)
                resultRows(job)
            } else {
                LKLoading()
            }
        }
        .refreshable { await load() }
        .lkToast($toast)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if job != nil {
                ToolbarItem(placement: .primaryAction) {
                    Button { confirmingDelete = true } label: { Label("Delete Job", systemImage: "trash") }
                        .disabled(busy)
                        // On the button, so the question points at it.
                        .confirmationDialog("Delete this job?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                            Button("Delete Job", role: .destructive) { act { try await model.delete(jobId) } }
                        } message: {
                            Text("It won’t run again. What it already reported stays in its chat.")
                        }
                }
            }
        }
        // A run that ends tells its result by itself; this is for what happened before.
        .task { await load() }
        .onChange(of: gone, initial: true) { _, gone in
            if gone { dismiss() }
        }
    }

    private func header(_ job: PrivateJob) -> some View {
        VStack(alignment: .leading, spacing: LK.Spacing.xs) {
            Text(PrivateJobWords.title(job))
                .font(LK.Typography.largeTitle)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: LK.Spacing.sm) {
                LKAgentAvatar(id: job.profile_id, palette: host.palette(job.profile_id), size: 28)
                    .accessibilityHidden(true)
                Text(host.name(job.profile_id) + " · " + PrivateWords.title(client.chat(job.chat_id)))
                    .font(LK.Typography.subheadline).foregroundStyle(.secondary).lineLimit(2)
            }
            Text(PrivateJobWords.schedule(job)).font(LK.Typography.subheadline).foregroundStyle(.secondary)
            TimelineView(.everyMinute) { context in
                PrivateJobStatusLine(status: PrivateJobWords.status(job, now: context.date))
            }
            if let trouble = PrivateJobWords.trouble(job) {
                PrivateJobStatusLine(status: .init(words: trouble, symbol: "exclamationmark.triangle.fill", tone: .bad))
            }
            // A run that failed usually says why in its result below: not twice.
            if let error = job.last_error, !job.running, !results.contains(where: { $0.text.contains(error) }) {
                LKNotice(.warning, error)
            }
        }
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func actions(_ job: PrivateJob) -> some View {
        LKFlow(spacing: 8, lineSpacing: 2) {
            if PrivateJobWords.canStop(job) {
                LKPillButton("Stop", systemImage: "stop.fill", filled: true, tint: LK.Palette.danger) {
                    act { try await model.stop(job.id) }
                }
            } else {
                LKPillButton("Run Now", systemImage: "play.fill", filled: true) { act { try await model.run(job.id) } }
            }
            if !job.enabled {
                LKPillButton("Resume", systemImage: "arrow.clockwise") { act { try await model.resume(job.id) } }
            } else if job.nextRun != nil {
                LKPillButton("Pause", systemImage: "pause.fill") { act { try await model.pause(job.id) } }
            }
        }
        .disabled(busy)
    }

    @ViewBuilder
    private func resultRows(_ job: PrivateJob) -> some View {
        let writing = model.writing[job.id] ?? ""
        LKSectionTitle("Results")
        if job.running {
            VStack(alignment: .leading, spacing: LK.Spacing.sm) {
                HStack(spacing: LK.Spacing.sm) {
                    ProgressView()
                    Text("Working…").font(LK.Typography.subheadline).foregroundStyle(.secondary)
                }
                if !writing.isEmpty { Text(LKMessageBubble.markdown(writing)).font(LK.Typography.body) }
            }
            .lkSoftCard(tint: LK.Palette.accent)
        }
        ForEach(results.reversed()) { result in
            VStack(alignment: .leading, spacing: LK.Spacing.xs) {
                if let date = result.date {
                    Text(ScheduleWords.dayAndTime(date)).font(LK.Typography.captionStrong).foregroundStyle(.secondary)
                }
                PrivateLongText(text: PrivateJobWords.body(result.text), lines: 8)
            }
            .lkSoftCard()
        }
        if reading {
            ProgressView().frame(maxWidth: .infinity)
        } else if let readFailure {
            LKEmpty.failed("Couldn’t Load the Results", readFailure) { Task { await load() } }
        } else {
            if results.isEmpty, !job.running {
                LKSectionNote("Nothing yet. Each run’s answer shows here and in its chat.")
            }
            if model.earlier[job.id] != nil {
                LKPillButton("Look Further Back") { loadEarlier() }
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private func act(_ work: @escaping () async throws -> Void) {
        Task {
            do { try await work() } catch { toast = LKToast(text: PrivateWords.reason(error)) }
        }
    }

    private func load() async {
        guard let job else { return }
        readFailure = nil
        reading = model.results[job.id] == nil
        defer { reading = false }
        do {
            try await model.loadResults(job)
        } catch {
            guard !Task.isCancelled else { return }
            readFailure = PrivateWords.reason(error)
        }
    }

    private func loadEarlier() {
        guard let job else { return }
        reading = true
        Task {
            defer { reading = false }
            do { try await model.loadEarlier(job) } catch { toast = LKToast(text: PrivateWords.reason(error)) }
        }
    }
}
