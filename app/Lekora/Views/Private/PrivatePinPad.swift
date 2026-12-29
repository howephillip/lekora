import SwiftUI

// Private's own 6-digit PIN (docs/designs/next/private-projects.png, 3 and 9). Its own keys, never the system
// keyboard, no Face ID, and the digits are never shown. Checking and saving happen on the Hermes machine: the
// screen only asks through its closures and says what came back.

/// What came back about a PIN.
enum PrivatePinOutcome: Equatable {
    case ok
    case wrong(triesLeft: Int)
    /// Too many wrong tries: nothing can be typed for this long.
    case wait(seconds: Int)
    /// It couldn't be asked (offline…), in words for the user.
    case failed(String)
    /// This iPhone doesn't have the key, in words for the user: only starting over helps without it.
    case noKey(String)
}

/// Why the PIN is asked for.
enum PrivatePinPurpose {
    /// To open Private.
    case enter(unlock: @MainActor (_ pin: String) async -> PrivatePinOutcome)
    /// The first one (or a new one after forgetting): typed twice, then saved.
    case choose(save: @MainActor (_ pin: String) async -> PrivatePinOutcome)
    /// The one there is, checked; then a new one, twice.
    case change(check: @MainActor (_ pin: String) async -> PrivatePinOutcome,
                save: @MainActor (_ old: String, _ new: String) async -> PrivatePinOutcome)
}

/// Where someone is in typing a PIN, and what each answer leads to. No views, so it can be tested.
struct PrivatePinEntry: Equatable {
    static let length = 6

    enum Step: Equatable {
        /// Typing the PIN to open Private.
        case enter
        /// Typing the one there is, before changing it.
        case current
        case choose
        case again
    }

    /// What to ask for, once six digits are in.
    enum Ask: Equatable {
        case unlock(String)
        case check(String)
        case save(old: String?, new: String)
    }

    let first: Step
    private(set) var step: Step
    private(set) var digits = ""
    private(set) var message: String?
    private var old: String?
    private var chosen: String?

    init(_ first: Step) {
        self.first = first
        step = first
    }

    var isFull: Bool { digits.count == Self.length }

    mutating func type(_ digit: Int) {
        guard !isFull, (0...9).contains(digit) else { return }
        message = nil
        digits.append(String(digit))
    }

    mutating func erase() {
        guard !digits.isEmpty else { return }
        digits.removeLast()
    }

    mutating func clear() { digits = "" }

    /// With six digits in: what to ask, or nil when the screen just moves on (to typing it again). False in
    /// `matched` when the second one isn't the first.
    mutating func complete() -> (ask: Ask?, matched: Bool) {
        guard isFull else { return (nil, true) }
        switch step {
        case .enter: return (.unlock(digits), true)
        case .current: return (.check(digits), true)
        case .choose:
            chosen = digits
            digits = ""
            step = .again
            return (nil, true)
        case .again:
            guard digits == chosen else {
                chosen = nil
                message = "Those didn’t match. Choose it again."
                return (nil, false)
            }
            return (.save(old: old, new: digits), true)
        }
    }

    /// After a mismatch has been shown.
    mutating func startOver() {
        digits = ""
        step = .choose
    }

    /// The answer to `ask`. True when everything is done.
    mutating func answered(_ ask: Ask, _ outcome: PrivatePinOutcome) -> Bool {
        let typed = digits
        digits = ""
        switch outcome {
        case .ok:
            if case .check = ask {
                old = typed
                step = .choose
                return false
            }
            digits = typed
            return true
        case .wrong(let left):
            message = "Wrong PIN. " + (left == 1 ? "1 try left." : "\(left) tries left.")
            restartAfterRefusal(ask)
        case .wait:
            message = nil
            restartAfterRefusal(ask)
        case .failed(let words), .noKey(let words):
            message = words
            if case .save = ask {
                chosen = nil
                step = .choose
            }
        }
        return false
    }

    /// Saving was refused because of the old PIN: that one is asked for again.
    private mutating func restartAfterRefusal(_ ask: Ask) {
        guard case .save = ask else { return }
        old = nil
        chosen = nil
        step = first
    }

    /// "4:59".
    static func countdown(_ seconds: Int) -> String {
        let s = max(0, seconds)
        return "\(s / 60):" + String(format: "%02d", s % 60)
    }
}

/// The whole screen: Cancel, what's asked, six dots and the keys. Present it full screen.
struct PrivatePinScreen: View {
    private let purpose: PrivatePinPurpose
    private let done: () -> Void
    private let cancel: () -> Void

    @State private var entry: PrivatePinEntry
    @State private var until: Date?
    @State private var asking: Task<Void, Never>?
    @State private var busy = false
    /// The dots, red, for the moment the screen says no.
    @State private var refused = false
    @State private var everRefused = false
    /// The last answer was that this iPhone doesn't have the key.
    @State private var noKey = false
    @State private var shakes = 0
    @State private var taps = 0

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// - Parameters:
    ///   - wait: seconds still to wait, when that's already known.
    ///   - done: the PIN was right, or the new one is saved. Close the screen there.
    init(_ purpose: PrivatePinPurpose, wait: Int = 0, done: @escaping () -> Void, cancel: @escaping () -> Void) {
        self.purpose = purpose
        self.done = done
        self.cancel = cancel
        let first: PrivatePinEntry.Step
        switch purpose {
        case .enter: first = .enter
        case .choose: first = .choose
        case .change: first = .current
        }
        _entry = State(initialValue: PrivatePinEntry(first))
        _until = State(initialValue: wait > 0 ? Date().addingTimeInterval(TimeInterval(wait)) : nil)
    }

    var body: some View {
        NavigationStack {
            // As drawn when it all fits. With large text the words scroll and the keys stay put.
            ViewThatFits(in: .vertical) {
                VStack(spacing: LK.Spacing.lg) {
                    header
                    answers
                    Spacer(minLength: 0)  // the keys stay where they are from one step to the next
                    keys()
                    footer
                }
                .padding(.bottom, LK.Spacing.sm)
                VStack(spacing: LK.Spacing.sm) {
                    ScrollView {
                        VStack(spacing: LK.Spacing.lg) {
                            header
                            footer
                        }
                        .padding(.bottom, LK.Spacing.xl)
                    }
                    .lkFadedBottom()
                    .id(entry.step)
                    answers
                    keys(size: 66, gap: 10)
                }
                .padding(.bottom, LK.Spacing.xs)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(LK.Canvas.page.ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        asking?.cancel()
                        cancel()
                    }
                }
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
        .interactiveDismissDisabled()
        .sensoryFeedback(.impact(weight: .light), trigger: taps)
        .sensoryFeedback(.error, trigger: shakes)
        .task(id: until) {
            guard let end = until else { return }
            LKSpoken.now(waitWords(Int(end.timeIntervalSinceNow.rounded(.up))))
            try? await Task.sleep(for: .seconds(max(0, end.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            until = nil
        }
        .onChange(of: entry.message) { _, words in
            if let words { LKSpoken.now(words) }
        }
        .onChange(of: entry.step) { _, _ in LKSpoken.now(title) }
        // Nothing half typed is left behind for whoever picks the phone up.
        .onChange(of: scenePhase) { _, phase in
            if phase == .background, !busy { entry.clear() }
        }
    }

    // MARK: - Words

    private var title: String {
        switch entry.step {
        case .enter: return "Private"
        case .current: return "Change private PIN"
        case .choose: return entry.first == .current ? "Choose a new private PIN" : "Choose a private PIN"
        case .again: return "Enter it again"
        }
    }

    private var detail: String {
        switch entry.step {
        case .enter: return "Enter your private PIN"
        case .current: return "First, the private PIN you use now."
        case .choose: return "Just for private things. Don’t use your iPhone’s code: someone who shares your phone may know it."
        case .again: return "The same 6 digits, to be sure."
        }
    }

    private var header: some View {
        VStack(spacing: LK.Spacing.sm) {
            if entry.step == .enter {
                Image(systemName: "lock")
                    .font(LK.Typography.largeTitle.weight(.regular))
                    .foregroundStyle(LK.Palette.accent)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .accessibilityHidden(true)
            }
            Text(title)
                .font(entry.step == .enter ? LK.Typography.largeTitle : LK.Typography.title.weight(.bold))
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                .accessibilityAddTraits(.isHeader)
            Text(detail)
                .font(LK.Typography.subheadline)
                .foregroundStyle(LK.Palette.quietText)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, LK.Spacing.xxl)
    }

    /// The drawing's words when a PIN is first chosen; on the way in, only after it was refused (the room is
    /// kept, so nothing jumps).
    @ViewBuilder
    private var footer: some View {
        let choosing = entry.first == .choose
        let shown = choosing || everRefused || noKey || until != nil
        VStack(spacing: LK.Spacing.sm) {
            if choosing { Text(Self.keyLine) }
            Text(Self.wayBack(choosing: choosing, noKey: noKey))
        }
        .font(LK.Typography.footnote)
        .foregroundStyle(LK.Palette.quietText)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, LK.Spacing.xl)
        .opacity(shown ? 1 : 0)
        .accessibilityHidden(!shown)
    }

    static let keyLine = "A key for them is kept in your iCloud Keychain. With iCloud Keychain off, it’s only on "
        + "this iPhone. If that key is lost, your private chats are gone."

    /// How to get back in: with a forgotten PIN, or without the key.
    static func wayBack(choosing: Bool, noKey: Bool) -> String {
        if noKey {
            return "Can’t get the key back? Connect this iPhone to your computer again with a new code, then tap "
                + "Start Over. That erases every private project, chat and file, for good."
        }
        return (choosing ? "Forgot it later? " : "Forgot it? ")
            + "Connect this iPhone to your computer again with a new code. A new PIN then erases every private "
            + "project, chat and file, for good."
    }

    private func waitWords(_ seconds: Int) -> String {
        "Too many wrong tries. Try again in \(PrivatePinEntry.countdown(seconds))."
    }

    // MARK: - Dots and keys

    private var answers: some View {
        VStack(spacing: LK.Spacing.sm) {
            dots
            status
        }
    }

    private var dots: some View {
        let tint = refused ? LK.Palette.danger : LK.Palette.accent
        return HStack(spacing: 18) {
            ForEach(0..<PrivatePinEntry.length, id: \.self) { index in
                let on = index < entry.digits.count
                Circle()
                    .fill(on ? tint : .clear)
                    .overlay { Circle().strokeBorder(tint, lineWidth: 1.5) }
                    .frame(width: 15, height: 15)
            }
        }
        .frame(minHeight: 28)
        .keyframeAnimator(initialValue: CGFloat(0), trigger: reduceMotion ? 0 : shakes) { row, x in
            row.offset(x: x)
        } keyframes: { _ in
            KeyframeTrack {
                LinearKeyframe(-14, duration: 0.06)
                LinearKeyframe(12, duration: 0.08)
                LinearKeyframe(-9, duration: 0.08)
                LinearKeyframe(6, duration: 0.08)
                LinearKeyframe(0, duration: 0.07)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Private PIN")
        .accessibilityValue("\(entry.digits.count) of \(PrivatePinEntry.length) entered")
    }

    /// One place for "wrong PIN" and the wait, two lines high whether or not there's anything to say.
    private var status: some View {
        ZStack {
            Text(verbatim: " \n ").hidden()
            if let until {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(waitWords(Int(until.timeIntervalSince(context.date).rounded(.up))))
                        .monospacedDigit()
                }
                .foregroundStyle(LK.Palette.danger)
            } else if let message = entry.message {
                Text(message).foregroundStyle(LK.Palette.danger)
            } else if busy {
                ProgressView()
            }
        }
        .font(LK.Typography.subheadline.weight(.semibold))
        .multilineTextAlignment(.center)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .minimumScaleFactor(0.6)
        .padding(.horizontal, LK.Spacing.xl)
    }

    private func keys(size: CGFloat = 76, gap: CGFloat = 14) -> some View {
        VStack(spacing: gap) {
            ForEach([[1, 2, 3], [4, 5, 6], [7, 8, 9]], id: \.self) { row in
                HStack(spacing: LK.Spacing.xl) {
                    ForEach(row, id: \.self) { key($0, size: size) }
                }
            }
            HStack(spacing: LK.Spacing.xl) {
                Color.clear.frame(width: size, height: size)
                key(0, size: size)
                Button {
                    taps += 1
                    entry.erase()
                } label: {
                    Image(systemName: "delete.left")
                        .font(.title2)
                        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                        .frame(width: size, height: size)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Delete")
            }
        }
        .disabled(locked)
        .opacity(until == nil ? 1 : 0.35)
    }

    private var locked: Bool { busy || refused || until != nil }

    private func key(_ digit: Int, size: CGFloat) -> some View {
        Button {
            type(digit)
        } label: {
            Text(verbatim: "\(digit)")
        }
        .buttonStyle(PrivateKeyStyle(size: size))
        .accessibilityAddTraits(.isKeyboardKey)
    }

    // MARK: - What happens

    private func type(_ digit: Int) {
        guard !locked, !entry.isFull else { return }
        taps += 1
        entry.type(digit)
        guard entry.isFull else { return }
        busy = true
        asking = Task { @MainActor in
            defer { busy = false }
            // The sixth dot is seen filled before anything changes.
            try? await Task.sleep(for: .seconds(0.15))
            guard !Task.isCancelled else { return }
            let (ask, matched) = entry.complete()
            if !matched {
                await refuse()
                entry.startOver()
                return
            }
            guard let ask else { return }
            let outcome = await outcome(of: ask)
            guard !Task.isCancelled else { return }
            if case .noKey = outcome { noKey = true } else { noKey = false }
            switch outcome {
            case .wrong:
                await refuse()
            case .wait(let seconds):
                await refuse()
                until = Date().addingTimeInterval(TimeInterval(seconds))
            case .ok, .failed, .noKey:
                break
            }
            if entry.answered(ask, outcome) { done() }
        }
    }

    private func refuse() async {
        everRefused = true
        refused = true
        shakes += 1
        try? await Task.sleep(for: .seconds(0.45))
        refused = false
    }

    private func outcome(of ask: PrivatePinEntry.Ask) async -> PrivatePinOutcome {
        switch (purpose, ask) {
        case (.enter(let unlock), .unlock(let pin)): return await unlock(pin)
        case (.choose(let save), .save(_, let new)): return await save(new)
        case (.change(let check, _), .check(let pin)): return await check(pin)
        case (.change(_, let save), .save(let old?, let new)): return await save(old, new)
        default: return .failed("Something went wrong. Close this and try again.")
        }
    }
}

/// A round number key.
private struct PrivateKeyStyle: ButtonStyle {
    let size: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.title.weight(.medium))
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)  // stays inside its circle
            .foregroundStyle(.primary)
            .frame(width: size, height: size)
            .background {
                Circle().fill(LK.Canvas.card).shadow(color: .black.opacity(0.08), radius: 5, y: 2)
                if configuration.isPressed { Circle().fill(.fill.secondary) }
            }
            .contentShape(Circle())
    }
}

#Preview("Choose a private PIN") {
    PrivatePinScreen(.choose(save: { _ in .ok }), done: {}, cancel: {})
}

#Preview("Enter (1 is wrong, 2 waits)") {
    PrivatePinScreen(.enter(unlock: { pin in
        pin.hasPrefix("2") ? .wait(seconds: 59) : pin == "000000" ? .ok : .wrong(triesLeft: 3)
    }), done: {}, cancel: {})
}

#Preview("Change") {
    PrivatePinScreen(.change(check: { _ in .ok }, save: { _, _ in .ok }), done: {}, cancel: {})
}
