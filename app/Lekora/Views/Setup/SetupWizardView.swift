import SwiftUI

/// Setup's pages before pairing (docs/setup-wizard.md), one thing on each: how this iPhone will reach Hermes, adding
/// Lekora to it, and scanning the code. Also Add a Hermes Instance, as a sheet with Cancel. What comes after
/// pairing is `SetupPagesView`.
public struct SetupWizardView: View {
    @ObservedObject public var gateway: GatewayClient
    /// Why the wizard is showing again (e.g. a computer no longer knows this phone).
    public var notice: String?
    /// Pairing another computer (from Computers), shown as a sheet with Cancel.
    public var addingComputer = false
    @Environment(\.dismiss) private var dismiss
    @State private var path: [SetupPage]
    @State private var way: SetupWay = .tailscale
    /// Came to Scan past the pages that say how to get a code.
    @State private var skipped = false
    @State private var pairingCodeInput = ""

    public init(gateway: GatewayClient, notice: String? = nil, addingComputer: Bool = false) {
        self.gateway = gateway
        self.notice = notice
        self.addingComputer = addingComputer
        // Also a code that's being used already: a link tapped while Lekora was closed.
        let hasReason = notice != nil || Self.isUsingCode(gateway.state)
        _path = State(initialValue: SetupPage.start(hasReason: hasReason))
        _skipped = State(initialValue: hasReason)
    }

    /// A code is being tried, or didn't work.
    private static func isUsingCode(_ state: GatewayConnectionState) -> Bool {
        if case .error = state { return true }
        return SetupWords.progress(state) != nil
    }

    public var body: some View {
        NavigationStack(path: $path) {
            page(SetupPage.root(adding: addingComputer))
                .navigationDestination(for: SetupPage.self) { page($0) }
        }
        .tint(LK.Palette.accent)
        // A pairing link tapped outside setup, or a reason to pair again: Scan says how it's going.
        .onChange(of: gateway.state) { _, state in
            if Self.isUsingCode(state) { showScan() }
        }
        .onChange(of: notice) { _, now in
            if now != nil { showScan() }
        }
    }

    private func showScan() {
        guard path.last != .scan else { return }
        LKKeyboard.dismiss()
        skipped = true
        path.append(.scan)
    }

    private func go(from page: SetupPage) {
        guard let next = page.next(way) else { return }
        LKKeyboard.dismiss()
        if way != .own { gateway.ownAddress = nil }
        skipped = false
        path.append(next)
    }

    private func page(_ page: SetupPage) -> some View {
        let step = page.step(adding: addingComputer)
        return Group {
            switch page {
            case .welcome:
                SetupWelcomePage(start: { go(from: .welcome) }, haveCode: {
                    gateway.ownAddress = nil
                    showScan()
                })
            case .connection: SetupConnectionPage(adding: addingComputer, way: $way) { go(from: .connection) }
            case .tailscale: SetupTailscalePage { go(from: .tailscale) }
            case .ownAddress: SetupOwnAddressPage(gateway: gateway) { go(from: .ownAddress) }
            case .addLekora: SetupAddLekoraPage { go(from: .addLekora) }
            case .scan:
                SetupScanPage(gateway: gateway, notice: notice, way: skipped ? nil : way, needsCommand: skipped,
                              pairingCodeInput: $pairingCodeInput)
            }
        }
        .setupStep(step.number, of: step.of)
        .toolbar {
            if addingComputer {
                ToolbarItem(placement: page == .connection ? .cancellationAction : .primaryAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}

// MARK: - 1. Welcome

private struct SetupWelcomePage: View {
    let start: () -> Void
    let haveCode: () -> Void
    @Environment(\.openURL) private var openURL

    var body: some View {
        LKPage {
            VStack(spacing: LK.Spacing.sm) {
                // Lekora's bird (owner's artwork, 2026-12-23).
                Image("LekoraMark")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 112, height: 112)
                    .accessibilityHidden(true)
                Text("Welcome to Lekora")
                    .font(LK.Typography.largeTitle)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility3)  // words stay whole
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                Text("Your Hermes agents, on your iPhone.")
                    .font(LK.Typography.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, LK.Spacing.xl)

            VStack(alignment: .leading, spacing: LK.Spacing.lg) {
                Text("What You Need").font(LK.Typography.headline).accessibilityAddTraits(.isHeader)
                need("server.rack", "A computer or server with Hermes on it")
                need("clock", "About five minutes")
            }
            .lkSoftCard(padding: 16)
            SetupQuietButton("Don't have Hermes yet?") { openURL(SetupLinks.hermes) }
                .accessibilityHint("Opens the Hermes website")
        }
        .scrollBounceBehavior(.basedOnSize)
        .lkBottomBar {
            LKPrimaryButton("Get Started", action: start)
            LKSecondaryButton("I Have a Code", systemImage: "qrcode.viewfinder", action: haveCode)
        }
    }

    private func need(_ symbol: String, _ words: String) -> some View {
        SetupIconRow(symbol: symbol) {
            Text(words).font(LK.Typography.body).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - 2. Connection

private struct SetupConnectionPage: View {
    let adding: Bool
    @Binding var way: SetupWay
    let next: () -> Void
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        LKPage {
            SetupHeader(symbol: "iphone.radiowaves.left.and.right",
                        title: adding ? "Add a Hermes Instance" : "Connect to Hermes",
                        words: "How should this iPhone reach Hermes?")
            choice(.tailscale, "network", "Anywhere, with Tailscale", "Works at home and away. Free for personal use.", tag: "Recommended")
            choice(.wifi, "wifi", "Only on My \(InstanceWords.wifi)", "Nothing to install. Stops working when you leave home.")
            choice(.own, "slider.horizontal.3", "My Own Setup", "For your own network, domain or tunnel.")
        }
        .scrollBounceBehavior(.basedOnSize)
        .animation(LK.Motion.respecting(reduceMotion, LK.Motion.snap), value: way)
        .sensoryFeedback(.selection, trigger: way)
        .lkBottomBar { LKPrimaryButton("Continue", action: next) }
    }

    private func choice(_ value: SetupWay, _ symbol: String, _ title: String, _ words: String, tag: String? = nil) -> some View {
        let on = way == value
        return Button { way = value } label: {
            HStack(spacing: LK.Spacing.md) {
                if !textSize.isAccessibilitySize { SetupIcon(symbol: symbol) }  // the words need the width
                VStack(alignment: .leading, spacing: 4) {
                    if let tag { LKTag(tag, symbol: "star.fill", tint: LK.Palette.accent) }
                    Text(title).font(LK.Typography.headline).foregroundStyle(.primary)
                    Text(words).font(LK.Typography.subheadline).foregroundStyle(LK.Palette.quietText)
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                SetupRadio(on: on)
            }
            .lkSoftCard(padding: 16)
            .overlay {
                RoundedRectangle(cornerRadius: LK.Radius.card, style: .continuous)
                    .strokeBorder(LK.Palette.accent, lineWidth: on ? 2 : 0)
            }
        }
        .buttonStyle(.lkPressable)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }
}

/// The mark of the one that's chosen.
struct SetupRadio: View {
    let on: Bool

    var body: some View {
        Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.title3)
            .foregroundStyle(on ? AnyShapeStyle(LK.Palette.accent) : AnyShapeStyle(.tertiary))
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .accessibilityHidden(true)
    }
}

// MARK: - 3. Tailscale, or your own address

private struct SetupTailscalePage: View {
    let next: () -> Void
    @Environment(\.openURL) private var openURL
    @State private var onTailscale = LKRoute.phoneOnTailscale()

    var body: some View {
        LKPage {
            SetupHeader(symbol: "network", title: "Set Up Tailscale",
                        words: "A free app that joins your iPhone and your computer, wherever you are. Sign in to the same account on both.")
            row("desktopcomputer", "On the Computer Hermes Runs On", "Download it, open it and sign in.") {
                Text("tailscale.com/download").font(LK.Typography.subheadline.weight(.semibold))
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)  // stays whole
                LKFlow {
                    SetupCopyButton(title: "Copy Link", text: SetupLinks.tailscaleDownload.absoluteString, spoken: "Copy the download link")
                    SetupShareButton(text: SetupLinks.tailscaleDownload.absoluteString, spoken: "Send the download link to that computer")
                }
            }
            row(onTailscale ? "checkmark" : "iphone", "On This iPhone",
                onTailscale ? "This iPhone is on Tailscale." : "Install it, open it and sign in. When it asks to be allowed, tap Allow.",
                tint: onTailscale ? LK.Palette.success : LK.Palette.accent) {
                if !onTailscale {
                    LKFlow {
                        LKPillButton("Get Tailscale", systemImage: "arrow.down.app") { openURL(LKRoute.tailscaleAppStore) }
                        LKPillButton("Open Tailscale", systemImage: "arrow.up.forward.app") { LKTailscaleHelp.open(openURL) }
                    }
                }
            }
            if !onTailscale {
                LKSectionNote("You can do this later. Until then Lekora works on your \(InstanceWords.wifi).")
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .lkBottomBar { LKPrimaryButton("Continue", action: next) }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in look() }
        // It can take a moment to come on after you're back.
        .task {
            while !Task.isCancelled {
                look()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    private func look() {
        let now = LKRoute.phoneOnTailscale()
        guard now != onTailscale else { return }
        onTailscale = now
        if now { LKSpoken.now("This iPhone is on Tailscale.") }
    }

    private func row<More: View>(_ symbol: String, _ title: String, _ words: String, tint: Color = LK.Palette.accent,
                                 @ViewBuilder more: () -> More) -> some View {
        SetupIconRow(symbol: symbol, tint: tint, alignment: .top) {
            VStack(alignment: .leading, spacing: LK.Spacing.xs) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(LK.Typography.headline)
                    Text(words).font(LK.Typography.subheadline).foregroundStyle(LK.Palette.quietText)
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
                more()
            }
        }
        .lkSoftCard(padding: 16)
    }
}

private struct SetupOwnAddressPage: View {
    let gateway: GatewayClient
    let next: () -> Void
    @State private var address = ""
    @State private var port = ""
    @State private var problem: SetupOwnAddress.Problem?
    @FocusState private var typing: Field?

    private enum Field { case address, port }

    var body: some View {
        LKPage {
            SetupHeader(symbol: "slider.horizontal.3", title: "My Own Setup",
                        words: "Where this iPhone finds Hermes on your network, domain or tunnel.")
            VStack(alignment: .leading, spacing: LK.Spacing.lg) {
                SetupField(title: "Address", words: "A name or an IP.",
                           complaint: problem.flatMap { $0 == .port ? nil : SetupWords.address($0) }) {
                    TextField("nas.example.com", text: $address)
                        .focused($typing, equals: .address)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.continue)
                        .onSubmit(go)
                        .accessibilityLabel("Address")
                }
                SetupField(title: "Port", words: "Leave empty to use the one in the code.",
                           complaint: problem == .port ? SetupWords.address(.port) : nil) {
                    TextField("Optional", text: $port)
                        .focused($typing, equals: .port)
                        .keyboardType(.numberPad)
                        .accessibilityLabel("Port, optional")
                }
            }
            .lkSoftCard(padding: 16)
            LKSectionNote("It has to reach Hermes directly. Lekora tries it together with the addresses in the code, checks it's your Hermes, and keeps it on this iPhone.")
        }
        .lkBottomBar { LKPrimaryButton("Continue", action: go) }
        .onChange(of: address) { _, _ in problem = nil }
        .onChange(of: port) { _, _ in problem = nil }
        .onAppear {
            if let own = gateway.ownAddress, address.isEmpty {
                address = own.host
                port = own.port.map(String.init) ?? ""
            }
        }
    }

    private func go() {
        do {
            gateway.ownAddress = try SetupOwnAddress(address: address, port: port)
            next()
        } catch {
            let why = error as? SetupOwnAddress.Problem ?? .address
            problem = why
            typing = why == .port ? .port : .address
            LKSpoken.now(SetupWords.address(why))
        }
    }
}

// MARK: - 4. Add Lekora to Hermes

private struct SetupAddLekoraPage: View {
    let next: () -> Void

    var body: some View {
        LKPage {
            SetupHeader(symbol: "puzzlepiece.extension", title: "Add Lekora to Hermes",
                        words: "Send this to the computer Hermes runs on, and run it in a terminal there.")
            VStack(alignment: .leading, spacing: LK.Spacing.sm) {
                SetupCommand(SetupWords.installCommand, share: true)
                Text(SetupWords.installExpect)
                    .font(LK.Typography.footnote).foregroundStyle(LK.Palette.quietText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
            .lkSoftCard(padding: 16)
            VStack(alignment: .leading, spacing: LK.Spacing.sm) {
                Text("Already added? Just run:").font(LK.Typography.headline)
                SetupCommand(SetupWords.pairCommand)
            }
            .lkSoftCard(padding: 16)
        }
        .scrollBounceBehavior(.basedOnSize)
        .lkBottomBar { LKPrimaryButton("I See the Code", action: next) }
    }
}

// MARK: - 5. Scan

private struct SetupScanPage: View {
    @ObservedObject var gateway: GatewayClient
    let notice: String?
    /// nil: came here without choosing.
    let way: SetupWay?
    /// The pages that say how to get a code were skipped.
    let needsCommand: Bool
    @Binding var pairingCodeInput: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingScanner = false
    /// The field for the link is open.
    @State private var typing = false
    /// Counts codes tried, so the same problem twice is still brought into view.
    @State private var tries = 0
    @State private var toast: LKToast?
    @FocusState private var focused: Bool

    private var isWorking: Bool { SetupWords.progress(gateway.state) != nil }

    /// What went wrong just now, or why setup is showing again.
    private var problem: SetupProblem? {
        if case .error(let reason) = gateway.state { return SetupWords.problem(reason) }
        return isWorking ? nil : notice.map(SetupWords.problem)
    }

    private var hasCode: Bool { !pairingCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    /// The code is fine but nothing answered: the same one can be tried again.
    private var canTryAgain: Bool { problem?.kind == .unreachable && gateway.triedCode != nil }

    private var network: String {
        way == nil || way == .wifi
            ? "Be on the same \(InstanceWords.wifi) as that computer. \(SetupWords.localNetwork)" : SetupWords.localNetwork
    }

    var body: some View {
        ScrollViewReader { page in
            LKPage {
                SetupHeader(symbol: "qrcode.viewfinder", title: "Scan the Code",
                            words: isWorking ? nil : "Point this iPhone at the square code Hermes shows.")
                    .id("top")
                if let progress = SetupWords.progress(gateway.state) {
                    SetupProgressCard(title: progress.title, words: progress.words)
                } else {
                    if let problem { SetupProblemCard(problem: problem) }
                    if needsCommand, problem?.command == nil { commandCard }
                    if problem == nil { networkCard }
                    otherWaysCard.id("scan")
                    LKSectionNote("A code works once, for 30 minutes. The connection is encrypted: only this iPhone and your Hermes can read it.")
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
        .navigationBarBackButtonHidden(isWorking)
        .sheet(isPresented: $showingScanner) {
            PairingScannerPage(onCode: { code in
                pairingCodeInput = code
                use(code)
            }, onPaste: pasteFromClipboard)
        }
    }

    /// Brings what's happening, or what went wrong, into view, and says it with VoiceOver.
    private func show(_ page: ScrollViewProxy) {
        guard let said = SetupWords.progress(gateway.state)?.title ?? problem?.title else { return }
        focused = false
        withAnimation(LK.Motion.respecting(reduceMotion, LK.Motion.appear)) { page.scrollTo("top", anchor: .top) }
        AccessibilityNotification.Announcement(said).post()
    }

    private var commandCard: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            Text("No code yet? Run this where Hermes runs:").font(LK.Typography.headline)
            SetupCommand(SetupWords.pairCommand)
        }
        .lkSoftCard(padding: 16)
    }

    private var networkCard: some View {
        SetupIconRow(symbol: "wifi", tint: KanbanBoard.ocean) {
            Text(network).font(LK.Typography.subheadline).fixedSize(horizontal: false, vertical: true)
        }
        .lkSoftCard(padding: 16)
        .accessibilityElement(children: .combine)
    }

    private var otherWaysCard: some View {
        VStack(alignment: .leading, spacing: LK.Spacing.sm) {
            Text("Can't Scan It?").font(LK.Typography.headline)
            Text("Copy the link shown under the code instead.")
                .font(LK.Typography.subheadline).foregroundStyle(LK.Palette.quietText)
            LKFlow {
                LKPillButton("Paste Code", systemImage: "doc.on.clipboard", action: pasteFromClipboard)
                if !typing {
                    LKPillButton("Type It", systemImage: "keyboard") { typing = true }
                }
            }
            if typing { linkField }
        }
        .lkSoftCard(padding: 16)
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
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                .accessibilityLabel("Pairing link")
                .padding(.horizontal, 14)
                .padding(.vertical, LK.Spacing.md)
                .frame(minHeight: 52)
                .background(LK.Canvas.page, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            LKPillButton("Connect", filled: true, action: connect)
                .disabled(!hasCode)
        }
    }

    @ViewBuilder
    private var mainButtons: some View {
        if focused {
            // Typing the link: its own Connect is the button, and the keyboard needs the room.
        } else if isWorking {
            LKPrimaryButton("Connecting…") {}.disabled(true)
        } else if canTryAgain {
            LKPrimaryButton("Try Again", systemImage: "arrow.clockwise") { gateway.triedCode.map(use) }
            LKSecondaryButton("Scan a New Code", systemImage: "qrcode.viewfinder") { showingScanner = true }
        } else {
            LKPrimaryButton("Scan the Code", systemImage: "qrcode.viewfinder") { showingScanner = true }
        }
    }

    private func connect() {
        guard hasCode, !isWorking else { return }
        use(pairingCodeInput)
    }

    private func pasteFromClipboard() {
        guard let string = UIPasteboard.general.string, !string.isEmpty else {
            toast = LKToast(text: "Nothing to paste. Copy the link that starts with lekora-pair:// first.")
            return
        }
        pairingCodeInput = string
        use(string)
    }

    private func use(_ code: String) {
        gateway.handlePairingPayload(code)
        tries += 1
    }
}
