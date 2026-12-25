import SwiftUI

/// Pairing with a Hermes instance: what Lekora is, get a code where Hermes runs, scan it (or paste it).
/// One main button, always in reach. Also Add an Instance, as a sheet with Cancel.
public struct SetupWizardView: View {
    @ObservedObject public var gateway: GatewayClient
    /// Why the wizard is showing again (e.g. a computer no longer knows this phone).
    public var notice: String?
    /// Pairing another computer (from Computers), shown as a sheet with Cancel.
    public var addingComputer = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pairingCodeInput: String = ""
    @State private var showingScanner: Bool = false
    /// The field for the link is open.
    @State private var typing = false
    /// Counts codes tried, so the same problem twice is still brought into view.
    @State private var tries = 0
    @State private var toast: LKToast?
    @FocusState private var focused: Bool

    public init(gateway: GatewayClient, notice: String? = nil, addingComputer: Bool = false) {
        self.gateway = gateway
        self.notice = notice
        self.addingComputer = addingComputer
    }

    private var isWorking: Bool { SetupWords.progress(gateway.state) != nil }

    /// What went wrong just now, or why setup is showing again.
    private var problem: SetupProblem? {
        if case .error(let reason) = gateway.state { return SetupWords.problem(reason) }
        return isWorking ? nil : notice.map(SetupWords.problem)
    }

    private var hasCode: Bool { !pairingCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    /// The code is fine but nothing answered: the same one can be tried again.
    private var canTryAgain: Bool { problem?.kind == .unreachable && hasCode }

    public var body: some View {
        NavigationStack {
            ScrollViewReader { page in
                LKPage {
                    hero.id("top")
                    if let progress = SetupWords.progress(gateway.state) {
                        SetupProgressCard(title: progress.title, words: progress.words)
                    } else {
                        if let problem { SetupProblemCard(problem: problem) }
                        getCodeCard
                        scanCard.id("scan")
                        LKSectionNote("A code works once, for 30 minutes. The connection is encrypted, and only this iPhone and your Hermes instance can read it.")
                    }
                }
                .animation(LK.Motion.respecting(reduceMotion, LK.Motion.appear), value: gateway.state)
                .onChange(of: gateway.state) { _, _ in show(page) }
                .onChange(of: tries) { _, _ in show(page) }
                .task(id: focused) {  // once the keyboard is up, the field and Connect sit above it
                    guard focused else { return }
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    guard !Task.isCancelled else { return }
                    withAnimation(LK.Motion.respecting(reduceMotion, LK.Motion.appear)) { page.scrollTo("scan", anchor: .top) }
                }
            }
            .lkBottomBar { mainButtons }
            .lkToast($toast, above: 84)
            .sheet(isPresented: $showingScanner) {
                PairingScannerPage(onCode: { code in
                    pairingCodeInput = code
                    handlePairingPayload(code)
                }, onPaste: pasteFromClipboard)
            }
            .toolbar {
                if addingComputer {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                }
            }
        }
        .tint(LK.Palette.accent)
    }

    /// Brings what's happening, or what went wrong, into view, and says it with VoiceOver.
    private func show(_ page: ScrollViewProxy) {
        let said = SetupWords.progress(gateway.state)?.title ?? problem?.title
        guard let said else { return }
        focused = false
        withAnimation(LK.Motion.respecting(reduceMotion, LK.Motion.appear)) { page.scrollTo("top", anchor: .top) }
        AccessibilityNotification.Announcement(said).post()
    }

    // MARK: - The page

    private var hero: some View {
        // Smaller once there's something to read under it.
        let quiet = problem != nil || isWorking
        return VStack(spacing: LK.Spacing.sm) {
            // Lekora's bird (owner's artwork, 2026-12-23).
            Image("LekoraMark")
                .resizable()
                .scaledToFit()
                .frame(width: quiet ? 64 : 96, height: quiet ? 64 : 96)
                .accessibilityHidden(true)
            Text(addingComputer ? "Add a Hermes Instance" : "Welcome to Lekora")
                .font(quiet ? LK.Typography.title : LK.Typography.largeTitle)
                .dynamicTypeSize(...DynamicTypeSize.accessibility3)  // words stay whole
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            if !quiet {
                Text(addingComputer ? "Your other instances stay connected."
                                    : "Chat with your Hermes agents from this iPhone. Two steps and you're in.")
                    .font(LK.Typography.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, addingComputer ? 0 : LK.Spacing.lg)
        .padding(.bottom, LK.Spacing.sm)
    }

    private var getCodeCard: some View {
        SetupStepCard(number: 1, title: "Get a Code") {
            Text("Where Hermes runs, open a terminal and run:")
                .font(LK.Typography.callout).foregroundStyle(.secondary)
            SetupCommand(SetupWords.pairCommand)
            DisclosureGroup {
                VStack(alignment: .leading, spacing: LK.Spacing.sm) {
                    Text("Hermes needs the Lekora plugin once. This backs up its settings, adds the plugin, restarts Hermes and shows your code:")
                        .font(LK.Typography.footnote).foregroundStyle(.secondary)
                    SetupCommand(SetupWords.installCommand)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, LK.Spacing.xs)
            } label: {
                Text("First time? Add the plugin")
                    .font(LK.Typography.subheadline.weight(.semibold))
                    .foregroundStyle(LK.Palette.accent)
                    .multilineTextAlignment(.leading)
                    .frame(minHeight: 44)
            }
        }
    }

    private var scanCard: some View {
        SetupStepCard(number: 2, title: "Scan It") {
            Text("Point this iPhone at the square code that appears. Can't scan it? Copy the link shown under it instead.")
                .font(LK.Typography.callout).foregroundStyle(.secondary)
            LKFlow {
                LKPillButton("Paste Code", systemImage: "doc.on.clipboard", action: pasteFromClipboard)
                if !typing {
                    LKPillButton("Type It", systemImage: "keyboard") { typing = true }
                }
            }
            if typing { linkField }
        }
    }

    private var linkField: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            TextField("lekora-pair://…", text: $pairingCodeInput)
                .font(LK.Typography.code)
                .focused($focused)
                .onAppear { focused = true }
                .submitLabel(.go)
                .onSubmit(connect)  // Return connects too
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif
                .accessibilityLabel("Pairing link")
                .padding(.horizontal, 14)
                .padding(.vertical, LK.Spacing.md)
                .frame(minHeight: 52)
                .background(LK.Canvas.page, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            LKPillButton("Connect", filled: true, action: connect)
                .disabled(!hasCode)
        }
    }

    // MARK: - The main button

    @ViewBuilder
    private var mainButtons: some View {
        if focused {
            // Typing the link: its own Connect is the button, and the keyboard needs the room.
        } else if isWorking {
            LKPrimaryButton("Connecting…") {}.disabled(true)
        } else if canTryAgain {
            LKPrimaryButton("Try Again", systemImage: "arrow.clockwise", action: connect)
            LKSecondaryButton("Scan a New Code", systemImage: "qrcode.viewfinder") { showingScanner = true }
        } else {
            LKPrimaryButton("Scan the Code", systemImage: "qrcode.viewfinder") { showingScanner = true }
        }
    }

    // MARK: - Actions

    private func connect() {
        guard hasCode, !isWorking else { return }
        handlePairingPayload(pairingCodeInput)
    }

    private func pasteFromClipboard() {
        #if os(iOS)
        guard let string = UIPasteboard.general.string, !string.isEmpty else {
            toast = LKToast(text: "Nothing to paste. Copy the link that starts with lekora-pair:// first.")
            return
        }
        pairingCodeInput = string
        handlePairingPayload(string)
        #endif
    }

    public func handlePairingPayload(_ payload: String) {
        gateway.handlePairingPayload(payload)
        tries += 1
    }
}

// MARK: - Words

/// Why pairing didn't work, in plain words, and what helps.
struct SetupProblem: Equatable {
    enum Kind { case wrongCode, unreachable, oldPlugin, notSafe, pairAgain, other }
    let kind: Kind
    let title: String
    let words: String
    /// To run where Hermes runs.
    var command: String?
}

/// What setup says. The app's connection code gives its reasons as sentences; these are the friendlier ones.
enum SetupWords {
    static let pairCommand = "hermes lekora pair"
    static let updateCommand = "hermes plugins install howephillip/lekora#plugin/lekora --enable && hermes gateway restart"
    /// The one command of docs/install.md.
    static let installCommand = "cp ~/.hermes/config.yaml ~/.hermes/config.yaml.pre-lekora && hermes plugins install howephillip/lekora#plugin/lekora --enable && hermes config set platforms.lekora.enabled true && hermes gateway restart && hermes lekora pair"

    static func progress(_ state: GatewayConnectionState) -> (title: String, words: String)? {
        switch state {
        case .probing: return ("Looking for Your Hermes Instance…", "Trying every address in the code. On slow \(InstanceWords.wifi) this can take a few seconds.")
        case .pairing: return ("Found It. Pairing…", "Introducing this iPhone to your Hermes instance.")
        case .connecting: return ("Paired. Connecting…", "Almost there.")
        case .connected, .disconnected, .error: return nil
        }
    }

    static func problem(_ reason: String) -> SetupProblem {
        func says(_ error: any LocalizedError) -> Bool { reason == error.errorDescription }

        if says(PairingLink.ParseError.notALekoraLink) {
            return SetupProblem(kind: .wrongCode, title: "That's Not a Lekora Code",
                                words: "Scan the square code from step 1, or paste the link under it. The link starts with lekora-pair://")
        }
        if says(PairingLink.ParseError.incomplete) {
            return SetupProblem(kind: .wrongCode, title: "Part of the Link Is Missing",
                                words: "Copy the whole link, from lekora-pair:// to its last letter, and paste it again.")
        }
        if says(PairingLink.ParseError.notEncrypted) {
            return SetupProblem(kind: .oldPlugin, title: "Hermes Needs a Newer Lekora Plugin",
                                words: "This code comes from an older plugin that doesn't encrypt the connection, so Lekora didn't use it. Update the plugin where Hermes runs, then make a new code:",
                                command: updateCommand)
        }
        if says(RouteProberError.certificateMismatch) {
            return SetupProblem(kind: .notSafe, title: "Lekora Didn't Connect, to Be Safe",
                                words: "What answered isn't the Hermes instance this code came from: its security certificate doesn't match. If you reinstalled Lekora there, make a new code and scan that one.")
        }
        if says(RouteProberError.allEndpointsFailed) || says(RouteProberError.timeout) {
            return SetupProblem(kind: .unreachable, title: "Can't Reach Your Hermes Instance",
                                words: "Nothing answered. Check that the machine Hermes runs on is on, and that this iPhone can reach it:")
        }
        // The plugin's own words (plugin/lekora/gateway.py, pairing).
        if reason.hasPrefix("Pairing code expired") {
            return SetupProblem(kind: .wrongCode, title: "This Code Has Expired",
                                words: "Codes work for 30 minutes. Run the command in step 1 again and scan the new one.")
        }
        if reason.hasPrefix("Pairing code is invalid") {
            return SetupProblem(kind: .wrongCode, title: "This Code Can't Be Used",
                                words: "Each code works only once, and this one was used already or isn't right. Run the command in step 1 again and scan the new one.")
        }
        if reason == GatewayClient.pairingRefused {
            return SetupProblem(kind: .wrongCode, title: "Your Hermes Instance Said No",
                                words: "It didn't accept this code. Run the command in step 1 again and scan the new one.")
        }
        // Why setup is showing again.
        if let name = between("Lekora now encrypts the connection to ", ", so this", in: reason) {
            return SetupProblem(kind: .pairAgain, title: "Please Pair Again",
                                words: "Lekora now encrypts the connection to \(name), so this iPhone needs a new code.")
        }
        if let name = between("This iPhone is no longer paired with ", ". Run the pair", in: reason) {
            return SetupProblem(kind: .pairAgain, title: "Please Pair Again",
                                words: "This iPhone is no longer paired with \(name). To connect again, scan a new code.")
        }
        if let name = between("This iPhone forgot ", ", but couldn't reach it", in: reason) {
            return SetupProblem(kind: .other, title: "Forgotten on This iPhone Only",
                                words: "\(name) couldn't be reached, so this iPhone is still on its list. To remove it there, find its ID with this command, then run it again with --revoke and the ID:",
                                command: "hermes lekora devices")
        }
        return SetupProblem(kind: .other, title: "That Didn't Work", words: reason)
    }

    private static func between(_ start: String, _ end: String, in text: String) -> String? {
        guard text.hasPrefix(start), let stop = text.range(of: end, options: .backwards), stop.lowerBound > start.endIndex else { return nil }
        return String(text[start.endIndex..<stop.lowerBound])
    }
}

// MARK: - Pieces

/// A numbered step in a soft card.
private struct SetupStepCard<Content: View>: View {
    let number: Int
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.md) {
            HStack(spacing: LK.Spacing.md) {
                Text("\(number)")
                    .font(.system(.headline, design: .rounded).weight(.bold))
                    .foregroundStyle(LK.Palette.accent)
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // stays inside its circle
                    .frame(width: 32, height: 32)
                    .background(LK.Palette.accent.opacity(0.16), in: Circle())
                    .accessibilityLabel("Step \(number)")
                Text(title).font(LK.Typography.title)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            content
        }
        .lkSoftCard(padding: 16)
    }
}

/// A command to run where Hermes runs, with Copy.
private struct SetupCommand: View {
    let command: String
    @State private var copied = 0
    @State private var showsCopied = false

    init(_ command: String) { self.command = command }

    var body: some View {
        // Beside each other when there's room, else Copy under it.
        LKHeadRow {
            Text(command)
                .font(LK.Typography.code)
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)  // words stay whole
                .textSelection(.enabled)
        } button: {
            LKPillButton(showsCopied ? "Copied" : "Copy", systemImage: showsCopied ? "checkmark" : "doc.on.doc") {
                #if os(iOS)
                UIPasteboard.general.string = command
                #endif
                copied += 1
            }
            .fixedSize()
            .accessibilityLabel(showsCopied ? "Copied" : "Copy the command")
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .background(LK.Canvas.page, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .sensoryFeedback(.success, trigger: copied)
        .task(id: copied) {
            guard copied > 0 else { return }
            showsCopied = true
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if !Task.isCancelled { showsCopied = false }
        }
    }
}

private struct SetupProgressCard: View {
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

/// What went wrong and what to try.
private struct SetupProblemCard: View {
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
        VStack(alignment: .leading, spacing: LK.Spacing.md) {
            VStack(alignment: .leading, spacing: LK.Spacing.sm) {
                HStack(alignment: .firstTextBaseline, spacing: LK.Spacing.sm) {
                    Image(systemName: symbol).foregroundStyle(LK.Palette.warning).accessibilityHidden(true)
                    Text(problem.title)
                }
                .font(LK.Typography.headline)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                Text(problem.words).font(LK.Typography.callout).textSelection(.enabled)
            }
            if let command = problem.command { SetupCommand(command) }
            if problem.kind == .unreachable { LKReachGuide() }
        }
        .lkSoftCard(padding: 16, tint: LK.Palette.warning)
    }
}

/// Setup couldn't reach the instance (docs/tailscale.md): the two ways a phone reaches Hermes.
struct LKReachGuide: View {
    @Environment(\.openURL) private var openURL
    @State private var onTailscale = LKRoute.phoneOnTailscale()

    var body: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.md) {
            way("At home", "wifi", KanbanBoard.ocean, "Join the same \(InstanceWords.wifi) as the machine Hermes runs on. If this iPhone asks about devices on your local network, tap Allow.")
            way("Anywhere", "network", LK.Palette.accent, "Install Tailscale on that machine and on this iPhone, signed in to the same account, then pair again. " +
                (onTailscale ? "This iPhone is on Tailscale." : "This iPhone isn't on Tailscale right now."))
            LKPillButton(onTailscale ? "Open Tailscale" : "Turn On Tailscale", systemImage: "network") { LKTailscaleHelp.open(openURL) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            onTailscale = LKRoute.phoneOnTailscale()
        }
    }

    private func way(_ title: String, _ symbol: String, _ tint: Color, _ words: String) -> some View {
        HStack(alignment: .top, spacing: LK.Spacing.md) {
            Image(systemName: symbol)
                .font(.footnote.weight(.bold))
                .foregroundStyle(tint)
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)  // stays inside its circle
                .frame(width: 28, height: 28)
                .background(tint.opacity(0.16), in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(LK.Typography.subheadline.weight(.semibold))
                Text(words).font(LK.Typography.subheadline).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
