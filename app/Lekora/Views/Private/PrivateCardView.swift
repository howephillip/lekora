import SwiftUI

// The confirm card for a private call, and the call while it's on. It looks and behaves like the approval card in
// ordinary chats: Deny first, then Allow, the system's buttons at the system's size and the same distance apart.
// Allow is never made bigger or moved closer to Deny (docs/private-calls.md).

/// Which card waits for an answer. Only one is shown at a time, so a card that arrives can't slide another's
/// Allow under a finger; the rest show one after another.
struct PrivateCallQueue: Equatable {
    /// The last one answered or expired, with why. Only one, so they don't pile up under newer messages.
    let over: [PrivateCallCard]
    let waiting: PrivateCallCard?
    /// Waiting behind it.
    let behind: Int

    init(cards: [PrivateCallCard], closed: [String: String], now: Date) {
        let open = cards.filter { closed[$0.card_id] == nil && $0.expires > now }
        over = Array(cards.filter { closed[$0.card_id] != nil || $0.expires <= now }.suffix(1))
        waiting = open.first
        behind = max(open.count - 1, 0)
    }

    var moreWords: String? {
        switch behind {
        case 0: return nil
        case 1: return "1 more call waiting"
        default: return "\(behind) more calls waiting"
        }
    }
}

/// A private chat's call cards and live calls; empty when there are none. Put it at the bottom of the messages.
struct PrivateCallPanel: View {
    @ObservedObject var model: PrivateCallModel
    let chatId: String
    let agentName: String

    var body: some View {
        VStack(spacing: LK.Spacing.sm) {
            if model.cards[chatId]?.isEmpty == false {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    VStack(spacing: LK.Spacing.sm) { stack(now: context.date) }
                }
            } else {
                liveCalls
            }
        }
        .task(id: chatId) { await model.load(chatId) }
    }

    /// The waiting card is always last: what's added above it doesn't move its buttons. How many wait behind it is
    /// said on its countdown line, so one arriving doesn't move them either.
    @ViewBuilder
    private func stack(now: Date) -> some View {
        let queue = PrivateCallQueue(cards: model.cards[chatId] ?? [], closed: model.closed, now: now)
        ForEach(queue.over) { card($0) }
        liveCalls
        if let waiting = queue.waiting { card(waiting, more: queue.moreWords).id(waiting.card_id) }
    }

    private var liveCalls: some View {
        ForEach(model.live[chatId] ?? []) { call in
            PrivateLiveCallView(model: model, call: call)
        }
    }

    private func card(_ card: PrivateCallCard, more: String? = nil) -> some View {
        PrivateCardView(model: model, card: card, agentName: agentName, more: more)
    }
}

struct PrivateCardView: View {
    @ObservedObject var model: PrivateCallModel
    let card: PrivateCallCard
    let agentName: String
    /// How many other calls wait for this one to be answered, in words.
    var more: String?

    @Environment(\.dynamicTypeSize) private var typeSize
    /// Goes up each time the buttons move on screen (and when they first show).
    @State private var moves = 0
    /// The `moves` after which they have stayed put. Until it catches up, Allow can't be tapped.
    @State private var rested = -1

    /// How long the buttons stay put before Allow can be tapped.
    static let settling = Duration.seconds(1)

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let closed = model.closed[card.card_id]
                ?? (card.expires <= context.date ? "Expired. Nothing was dialled." : nil)
            PrivateCallBox(waiting: closed == nil) {
                VStack(alignment: .leading, spacing: LK.Spacing.md) {
                    LKCardHead("\(agentName) wants to make a phone call", "phone.fill",
                               tint: closed == nil ? LK.Palette.warning : nil)
                    // Once it's answered, only who it was for stays: the chat isn't left with a page of small print.
                    who
                    if let closed {
                        LKPromptOutcome((closed, "phone.down", nil))
                    } else {
                        details
                        buttons
                            // Whatever moved them (a card, a reply, a scroll), a tap aimed elsewhere mustn't dial.
                            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY.rounded() }
                                action: { _ in moves += 1 }
                            .task(id: moves) {
                                try? await Task.sleep(for: Self.settling)
                                if !Task.isCancelled { rested = moves }
                            }
                        Text([LKPromptText.timeLeft(until: card.expires, now: context.date), more]
                            .compactMap { $0 }.joined(separator: " · "))
                            .font(LK.Typography.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    if let problem = model.problems[card.card_id] { LKCardProblem(problem) }
                }
            }
        }
    }

    private var who: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.xxs) {
            Text(card.number)
                .font(LK.Typography.title.monospacedDigit())
            if !card.recipient.isEmpty {
                Text(card.recipient).font(LK.Typography.callout)
            }
            Text("From \(card.from_number)")
                .font(LK.Typography.footnote)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    /// Everything the calling voice is told and what the call leaves behind: all of it, however long. Not
    /// selectable: private words don't go to the clipboard.
    private var details: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.md) {
            Text("What the caller will be told")
                .font(LK.Typography.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text(card.brief)
                .font(LK.Typography.callout)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(LK.Spacing.md)
                .background(LK.Canvas.page, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            Text("What this leaves behind")
                .font(LK.Typography.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            ForEach(Array(card.leftBehind.enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(LK.Typography.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var buttons: some View {
        // Side by side, or one under the other when they don't fit (large text). Large ones stand further apart.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: typeSize.isAccessibilitySize ? LK.Spacing.xl : LK.Spacing.md) { choices }
            VStack(alignment: .leading, spacing: LK.Spacing.lg) { choices }
        }
        .disabled(model.sending[card.card_id] != nil)
        .controlSize(.regular)
    }

    @ViewBuilder
    private var choices: some View {
        Button(role: .destructive) {
            Task { await model.deny(card) }
        } label: {
            label("Deny", sending: "private.card.decline")
        }
        .buttonStyle(.bordered)

        Button {
            Task { await model.allow(card) }
        } label: {
            label("Allow", sending: "private.card.approve")
        }
        .buttonStyle(.lkProminent)
        .tint(LK.Palette.accent)
        .disabled(rested != moves)
    }

    private func label(_ title: String, sending type: String) -> some View {
        HStack(spacing: 6) {
            if model.sending[card.card_id] == type { ProgressView().controlSize(.small) }
            Text(title)
        }
    }
}

extension PrivateCallCard {
    /// What the instance says stays behind, and that the calling service may train on the call.
    var leftBehind: [String] {
        stays.contains { $0.localizedCaseInsensitiveContains("train") } ? stays
            : stays + [PrivateCallSetupSheet.training]
    }
}

private struct PrivateLiveCallView: View {
    @ObservedObject var model: PrivateCallModel
    let call: PrivateLiveCall

    var body: some View {
        let stopping = model.stopping.contains(call.card_id)
        PrivateCallBox(waiting: false) {
            VStack(alignment: .leading, spacing: LK.Spacing.md) {
                LKCardHead("Calling \(call.number)", "phone.connection.fill", tint: LK.Palette.accent,
                           words: stopping ? "Hanging up…" : "What was said shows here when it ends.")
                Button("Stop Call", role: .destructive) { Task { await model.stop(call) } }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(model.sending[call.card_id] != nil || stopping)
                if let problem = model.problems[call.card_id] { LKCardProblem(problem) }
            }
        }
    }
}

/// A card on the chat's page, outlined while it waits for you.
private struct PrivateCallBox<Content: View>: View {
    let waiting: Bool
    @ViewBuilder let content: Content

    var body: some View {
        HStack {
            content
                .lkSoftCard(padding: LK.Spacing.lg)
                .frame(maxWidth: 420, alignment: .leading)
                .overlay {
                    RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous)
                        .strokeBorder(waiting ? LK.Palette.warning.opacity(0.6) : .clear, lineWidth: 1.5)
                }
            Spacer(minLength: LK.Spacing.xl)
        }
    }
}
