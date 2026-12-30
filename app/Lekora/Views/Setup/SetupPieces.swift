import SwiftUI

// The pieces setup's pages are made of (docs/setup-wizard.md), in the look of the rest of the app.

// MARK: - The page

extension View {
    /// "Step 2 of 6" in the bar on top.
    func setupStep(_ number: Int, of all: Int) -> some View {
        dynamicTypeSize(...DynamicTypeSize.accessibility2)  // words stay whole
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { SetupStepLine(number: number, all: all) }
            }
    }
}

private struct SetupStepLine: View {
    let number: Int
    let all: Int

    var body: some View {
        VStack(spacing: 5) {
            Text("Step \(number) of \(all)").font(LK.Typography.captionStrong).foregroundStyle(LK.Palette.quietText)
            HStack(spacing: 4) {
                ForEach(1...all, id: \.self) { step in
                    Capsule().fill(step <= number ? AnyShapeStyle(LK.Palette.accent) : AnyShapeStyle(Color.secondary.opacity(0.25)))
                        .frame(width: 18, height: 4)
                }
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // the bar's height is fixed
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(number) of \(all)")
    }
}

/// What the page is for: a symbol, its title and a line under it.
struct SetupHeader: View {
    let symbol: String
    let title: String
    var words: String?
    var tint: Color = LK.Palette.accent

    var body: some View {
        VStack(spacing: LK.Spacing.sm) {
            Image(systemName: symbol)
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(tint)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 64, height: 64)
                .background(tint.opacity(0.16), in: Circle())
                .accessibilityHidden(true)
            Text(title)
                .font(.title.weight(.bold))
                .dynamicTypeSize(...DynamicTypeSize.accessibility3)  // words stay whole
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if let words {
                Text(words)
                    .font(LK.Typography.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, LK.Spacing.sm)
        .padding(.bottom, LK.Spacing.sm)
    }
}

/// A symbol in a soft circle, beside words.
struct SetupIcon: View {
    let symbol: String
    var tint: Color = LK.Palette.accent
    var size: CGFloat = 40

    var body: some View {
        Image(systemName: symbol)
            .font(size > 36 ? .headline : .footnote.weight(.bold))
            .foregroundStyle(tint)
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // stays inside its circle
            .frame(width: size, height: size)
            .background(tint.opacity(0.16), in: Circle())
            .accessibilityHidden(true)
    }
}

/// A symbol beside words; above them with the largest text, which needs the width.
struct SetupIconRow<Content: View>: View {
    let symbol: String
    var tint: Color = LK.Palette.accent
    var size: CGFloat = 40
    var alignment: VerticalAlignment = .center
    @ViewBuilder let content: Content
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        let layout = textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: LK.Spacing.sm))
            : AnyLayout(HStackLayout(alignment: alignment, spacing: LK.Spacing.md))
        layout {
            SetupIcon(symbol: symbol, tint: tint, size: size)
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Words that do something, for what most people don't need.
struct SetupQuietButton: View {
    let title: String
    let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title).font(LK.Typography.subheadline.weight(.semibold)).foregroundStyle(LK.Palette.accent)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.lkPressable)
    }
}

// MARK: - A command to run where Hermes runs

/// How a command is broken into lines: only between its words, never inside one, and never cut off.
enum SetupCommandLines {
    static func lines(_ command: String, columns: Int) -> [String] {
        var lines: [String] = []
        for word in command.split(separator: " ").map(String.init) {
            if let last = lines.last, last.count + 1 + word.count <= columns {
                lines[lines.count - 1] = last + " " + word
            } else {
                lines.append(word)
            }
        }
        return lines
    }

    static func longestWord(_ command: String) -> Int { command.split(separator: " ").map(\.count).max() ?? 0 }

    /// The size at which the longest word still fits. `advance`: a letter's width at size 1.
    static func size(_ command: String, wanted: CGFloat, width: CGFloat, advance: CGFloat) -> CGFloat {
        let longest = CGFloat(longestWord(command))
        guard longest > 0, width > 0 else { return wanted }
        return min(wanted, width / (longest * advance))
    }

    static func columns(width: CGFloat, size: CGFloat, advance: CGFloat) -> Int {
        max(1, Int((width / (size * advance) + 0.001).rounded(.down)))
    }
}

struct SetupCommandText: View {
    let command: String
    @ScaledMetric(relativeTo: .callout) private var wanted: CGFloat = 16
    @State private var width: CGFloat = 0

    private static let advance: CGFloat = {
        let font = UIFont.monospacedSystemFont(ofSize: 100, weight: .regular)
        return ("0" as NSString).size(withAttributes: [.font: font]).width / 100
    }()

    var body: some View {
        let room = width > 0 ? width : 260
        let size = SetupCommandLines.size(command, wanted: min(wanted, 28), width: room, advance: Self.advance)
        let columns = SetupCommandLines.columns(width: room, size: size, advance: Self.advance)
        Text(SetupCommandLines.lines(command, columns: columns).joined(separator: "\n"))
            .font(.system(size: size, design: .monospaced))
            .fixedSize()
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .accessibilityLabel(command)
    }
}

/// A command with Copy, and Share to send it to that computer.
struct SetupCommand: View {
    let command: String
    var share = false

    init(_ command: String, share: Bool = false) {
        self.command = command
        self.share = share
    }

    var body: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.xs) {
            SetupCommandText(command: command)
            LKFlow {
                SetupCopyButton(text: command, spoken: "Copy the command")
                if share { SetupShareButton(text: command, spoken: "Send the command to that computer") }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, LK.Spacing.md)
        .padding(.bottom, 6)
        .background(LK.Canvas.page, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

struct SetupCopyButton: View {
    var title = "Copy"
    let text: String
    let spoken: String
    @State private var copied = 0
    @State private var showsCopied = false

    var body: some View {
        LKPillButton(showsCopied ? "Copied" : title, systemImage: showsCopied ? "checkmark" : "doc.on.doc") {
            UIPasteboard.general.string = text
            copied += 1
        }
        .accessibilityLabel(showsCopied ? "Copied" : spoken)
        .sensoryFeedback(.success, trigger: copied)
        .task(id: copied) {
            guard copied > 0 else { return }
            showsCopied = true
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if !Task.isCancelled { showsCopied = false }
        }
    }
}

struct SetupShareButton: View {
    let text: String
    let spoken: String

    var body: some View {
        ShareLink(item: text) { LKPillLabel("Share", systemImage: "square.and.arrow.up") }
            .buttonStyle(.lkPressable)
            .accessibilityLabel(spoken)
    }
}

// MARK: - Fields

/// A line to type in, under its name.
struct SetupField<Field: View>: View {
    let title: String
    var words: String?
    /// What's wrong with it, in place of its words: right under it, so the keyboard can't cover it.
    var complaint: String?
    @ViewBuilder let field: Field

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(LK.Typography.headline)
            field
                .padding(.horizontal, 14)
                .frame(minHeight: 50)
                .background(LK.Canvas.page, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            if let complaint {
                SetupComplaint(complaint)
            } else if let words {
                Text(words).font(LK.Typography.footnote).foregroundStyle(LK.Palette.quietText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SetupComplaint: View {
    let words: String

    init(_ words: String) { self.words = words }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: LK.Spacing.sm) {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(LK.Palette.warning).accessibilityHidden(true)
            Text(words)
        }
        .font(LK.Typography.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Cards

/// Something being done: a spinner and what it is.
struct SetupProgressCard: View {
    let title: String
    let words: String

    var body: some View {
        HStack(alignment: .top, spacing: LK.Spacing.md) {
            ProgressView().padding(.top, 2)
            VStack(alignment: .leading, spacing: LK.Spacing.xs) {
                Text(title).font(LK.Typography.headline)
                Text(words).font(LK.Typography.subheadline).foregroundStyle(.secondary)
            }
        }
        .lkSoftCard(padding: 16)
        .accessibilityElement(children: .combine)
    }
}

/// Something good, or something to look at: a symbol, a title and words, with room for more under them.
struct SetupResultCard<More: View>: View {
    let symbol: String
    let tint: Color
    let title: String
    let words: String?
    @ViewBuilder let more: More

    var body: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.md) {
            VStack(alignment: .leading, spacing: LK.Spacing.sm) {
                HStack(alignment: .firstTextBaseline, spacing: LK.Spacing.sm) {
                    Image(systemName: symbol).foregroundStyle(tint).accessibilityHidden(true)
                    Text(title)
                }
                .font(LK.Typography.headline)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                if let words { Text(words).font(LK.Typography.callout).fixedSize(horizontal: false, vertical: true) }
            }
            more
        }
        .lkSoftCard(padding: 16, tint: tint)
    }
}

extension SetupResultCard where More == EmptyView {
    init(symbol: String, tint: Color, title: String, words: String?) {
        self.init(symbol: symbol, tint: tint, title: title, words: words) { EmptyView() }
    }
}

/// What went wrong while pairing and what to try.
struct SetupProblemCard: View {
    let problem: SetupProblem

    private var symbol: String {
        switch problem.kind {
        case .wrongCode: return "qrcode"
        case .unreachable: return "wifi.slash"
        case .oldPlugin: return "arrow.down.circle"
        case .notSafe: return "lock.trianglebadge.exclamationmark"
        case .pairAgain: return "arrow.triangle.2.circlepath"
        case .other: return "exclamationmark.triangle"
        }
    }

    var body: some View {
        SetupResultCard(symbol: symbol, tint: LK.Palette.warning, title: problem.title, words: problem.words) {
            if let command = problem.command { SetupCommand(command) }
            if problem.kind == .unreachable { LKReachGuide() }
        }
    }
}

/// How the test message is going. Nothing while there's none.
struct SetupTestCard: View {
    let work: SetupModel.Work

    var body: some View {
        switch work {
        case .idle, .needsRestart: EmptyView()
        case .saving: SetupProgressCard(title: "Saving…", words: "Telling Hermes which model to use.")
        case .testing: SetupProgressCard(title: SetupWords.testing, words: "This can take up to a minute.")
        case .answered(let seconds):
            SetupResultCard(symbol: "checkmark.circle.fill", tint: LK.Palette.success, title: SetupWords.answered(seconds),
                            words: "It's ready to chat.")
        case .failed(let problem):
            SetupResultCard(symbol: "exclamationmark.triangle.fill", tint: LK.Palette.warning, title: problem.title, words: problem.words)
        }
    }

    /// What VoiceOver says by itself.
    static func spoken(_ work: SetupModel.Work) -> String? {
        switch work {
        case .idle, .needsRestart, .saving: return nil
        case .testing: return SetupWords.testing
        case .answered(let seconds): return SetupWords.answered(seconds)
        case .failed(let problem): return "\(problem.title). \(problem.words)"
        }
    }
}

/// The connection dropped: the page stays as it is.
struct SetupOfflineNotice: View {
    @ObservedObject var gateway: GatewayClient

    var body: some View {
        if !gateway.isOnline {
            LKNotice(.progress, "Not connected to \(InstanceWords.name(gateway)) right now. Lekora keeps trying, and carries on from here.")
        }
    }
}

/// Setup couldn't reach the instance (docs/tailscale.md): the two ways a phone reaches Hermes.
struct LKReachGuide: View {
    @Environment(\.openURL) private var openURL
    @State private var onTailscale = LKRoute.phoneOnTailscale()

    var body: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.md) {
            way("At home", "wifi", KanbanBoard.ocean, "Join the same \(InstanceWords.wifi) as the computer Hermes runs on. \(SetupWords.localNetwork)")
            way("Anywhere", "network", LK.Palette.accent, "Install Tailscale on that computer and on this iPhone, signed in to the same account, then pair again. " +
                (onTailscale ? "This iPhone is on Tailscale." : "This iPhone isn't on Tailscale right now."))
            LKPillButton(onTailscale ? "Open Tailscale" : "Turn On Tailscale", systemImage: "network") { LKTailscaleHelp.open(openURL) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            onTailscale = LKRoute.phoneOnTailscale()
        }
    }

    private func way(_ title: String, _ symbol: String, _ tint: Color, _ words: String) -> some View {
        SetupIconRow(symbol: symbol, tint: tint, size: 28, alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(LK.Typography.subheadline.weight(.semibold))
                Text(words).font(LK.Typography.subheadline).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
