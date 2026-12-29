import SwiftUI

// Restarting Hermes from the app (docs/restart.md): the words, the question, and the part of an instance's page.

enum RestartWords {
    static let title = "Restart Hermes?"
    static let now = "Restart Now"
    static let wait = "Wait for Them"

    /// What's running, as `hermes.restart.status` counts it: "2 agents working · 1 background task". nil: nothing.
    static func running(busy: Int, background: Int) -> String? {
        var parts: [String] = []
        if busy > 0 { parts.append(busy == 1 ? "1 agent working" : "\(busy) agents working") }
        if background > 0 { parts.append(background == 1 ? "1 background task" : "\(background) background tasks") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Nothing is running, and it could be asked.
    static func isIdle(_ status: HermesRestartReply?) -> Bool {
        status.map { running(busy: $0.busy, background: $0.background ?? 0) == nil } ?? false
    }

    /// Only agents are waited for (background tasks are stopped either way), so waiting needs one working, or
    /// not knowing whether one is.
    static func canWait(_ status: HermesRestartReply?) -> Bool { status.map { $0.busy > 0 } ?? true }

    static let resend = "Messages sent while it restarts need sending again."
    static let cutOff = "Restart Now cuts off replies, which carry on afterwards."

    static func meaning(_ status: HermesRestartReply?) -> String {
        guard let status else {
            return "Agents may be working.\n\(cutOff) Background tasks are stopped either way. \(resend)"
        }
        let background = status.background ?? 0
        guard let counts = running(busy: status.busy, background: background) else {
            return "Hermes and its chat apps are offline for a moment. " + resend
        }
        if status.busy == 0 { return "\(counts)\nRestarting stops background tasks. \(resend)" }
        return "\(counts)\n\(cutOff) " + (background > 0 ? "Background tasks are stopped either way. " : "") + resend
    }
    /// The question after leaving Keys.
    static func afterKeys(_ status: HermesRestartReply?) -> String {
        "Your key change works after a restart.\n" + meaning(status)
    }

    static let restarting = "Restarting Hermes…"
    static let waiting = "Waiting to restart"
    static let waitingNote = "Hermes restarts when the agents are done. " + cutOff
        + " Messages sent meanwhile need sending again."
    static let comingBack = "This page updates when it's back. " + resend
    static let stuck = "Hermes hasn't come back. Check the computer it runs on."

    static func problem(_ error: Error) -> String {
        switch (error as? HostError)?.code {
        case "HERMES_STOPPING": return "Hermes is already shutting down."
        case "RESTART_UNAVAILABLE": return "This Hermes can't be restarted from the app."
        case "DISCONNECTED", "TIMEOUT": return "The connection dropped. Try again once it's back."
        default: return "Hermes couldn't start the restart."
        }
    }
}

/// On an instance's page: the button (only where this Hermes can be restarted), or how the restart is going.
struct HermesRestartSection: View {
    @ObservedObject var gateway: GatewayClient
    /// The question is up, with what's running.
    @State private var asking: Question?
    @State private var looking = false
    @State private var problem: String?

    private struct Question { let status: HermesRestartReply? }

    var body: some View {
        if gateway.restartingFrom != nil {
            progress
        } else if gateway.hermesBoot != nil {
            LKSecondaryButton("Restart Hermes", systemImage: "arrow.clockwise") { ask() }
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)  // stays a button
                .disabled(!gateway.isOnline || looking)
                .alert(RestartWords.title, isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }),
                       presenting: asking) { question in
                    // With nothing running, not "now": work that has just started is still waited for.
                    Button(RestartWords.now, role: RestartWords.isIdle(question.status) ? nil : .destructive) {
                        restart(now: !RestartWords.isIdle(question.status))
                    }
                    if RestartWords.canWait(question.status), !RestartWords.isIdle(question.status) {
                        Button(RestartWords.wait) { restart(now: false) }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: { question in
                    Text(RestartWords.meaning(question.status))
                }
                .padding(.top, LK.Spacing.lg)
            LKSectionNote("Some changes, like a new key, only work after Hermes restarts.")
            if let problem { LKNotice(.warning, problem) }
        }
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            if gateway.restartOverdue {
                LKNotice(.warning, RestartWords.stuck)
            } else {
                let waiting = gateway.restartWaiting && gateway.isOnline
                HStack(spacing: LK.Spacing.md) {
                    ProgressView()
                    Text(waiting ? RestartWords.waiting + "…" : RestartWords.restarting)
                        .font(LK.Typography.body.weight(.semibold))
                }
                .accessibilityElement(children: .combine)
                LKSectionNote(waiting ? RestartWords.waitingNote : RestartWords.comingBack)
                if waiting {
                    LKPillButton(RestartWords.now, systemImage: "arrow.clockwise", tint: LK.Palette.danger) { restart(now: true) }
                }
            }
            if let problem { LKNotice(.warning, problem) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, LK.Spacing.lg)
    }

    private func ask() {
        problem = nil
        looking = true
        Task {
            let status = await gateway.restartStatus()
            looking = false
            asking = Question(status: status)
        }
    }

    private func restart(now: Bool) {
        problem = nil
        Task {
            do { try await gateway.restartHermes(now: now) } catch { problem = RestartWords.problem(error) }
        }
    }
}
