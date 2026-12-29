import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// The lock screen and the app switcher's card (docs/app-lock.md). Each has a window of its own, above
// every sheet, full-screen cover, alert and call screen, so none of them can show through.

/// What you see while Lekora is locked.
struct AppLockScreen: View {
    @ObservedObject var lock: AppLock
    @ObservedObject var stops = AppLockStops.shared
    @ScaledMetric(relativeTo: .largeTitle) private var markSize: CGFloat = 84

    var body: some View {
        VStack(spacing: LK.Spacing.xl) {
            Spacer()
            Image("LekoraMark")
                .resizable()
                .scaledToFit()
                .frame(width: min(markSize, 120), height: min(markSize, 120))
                .accessibilityHidden(true)
            Text("Lekora is locked")
                .font(.title.weight(.bold))
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            stopButtons
            Spacer()
            if let problem = lock.problem {
                Text(problem)
                    .font(LK.Typography.subheadline)
                    .foregroundStyle(LK.Palette.quietText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: LK.Spacing.md) {
                let method = lock.method
                LKPrimaryButton(method == .passcode ? "Unlock with Passcode" : "Unlock with \(method.name)",
                                systemImage: method.symbol) {
                    Task { await lock.unlock() }
                }
                if method != .passcode {
                    Button {
                        Task { await lock.unlockWithPasscode() }
                    } label: {
                        Text("Use Passcode")
                            .font(LK.Typography.headline)
                            .foregroundStyle(LK.Palette.accent)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.large)
                }
            }
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        }
        .padding(.horizontal, LK.Spacing.lg)
        .padding(.bottom, LK.Spacing.md)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LK.Canvas.page.ignoresSafeArea())
        .tint(LK.Palette.accent)
        .onAppear {
            stops.refresh()
            lock.askIfDue()
        }
    }

    /// Only while there's something to stop. No Face ID: it only makes the phone quieter.
    @ViewBuilder
    private var stopButtons: some View {
        if !stops.kinds.isEmpty {
            VStack(spacing: LK.Spacing.md) {
                ForEach(stops.kinds) { kind in
                    Button {
                        stops.stop(kind)
                    } label: {
                        Label(kind.title, systemImage: kind.symbol)
                            .font(LK.Typography.headline)
                            .foregroundStyle(LK.Palette.danger)
                            .padding(.horizontal, LK.Spacing.md)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.large)
                }
            }
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        }
    }
}

/// The app switcher's card: the bird and a lock on a solid ground, with nothing of the app showing through.
private struct AppLockCover: View {
    var body: some View {
        VStack(spacing: LK.Spacing.xl) {
            Image("LekoraMark")
                .resizable()
                .scaledToFit()
                .frame(width: 84, height: 84)
            Image(systemName: "lock")
                .font(.system(size: 30, weight: .semibold))
        }
        .accessibilityElement()
        .accessibilityLabel("Lekora is locked")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LK.Canvas.card.ignoresSafeArea())
    }
}

#if canImport(UIKit)
/// Marks Lekora's own windows, so nothing is ever put on them by mistake.
final class AppLockWindow: UIWindow {}

@MainActor
final class AppLockWindows: AppLockPresenting {
    weak var lock: AppLock?
    private weak var scene: UIWindowScene?
    private(set) var lockWindow: AppLockWindow?
    private(set) var coverWindow: AppLockWindow?
    /// The app's window, to be typed in again afterwards.
    private weak var appWindow: UIWindow?
    private var wanted = (lockScreen: false, cover: false)
    private var observers: [NSObjectProtocol] = []
    /// The windows kept from VoiceOver and Voice Control behind the lock screen, and what each said before.
    private let unheard = NSMapTable<UIWindow, NSNumber>.weakToStrongObjects()

    init(center: NotificationCenter = .default) {
        // Nothing types behind the lock screen.
        observers.append(center.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated {
                if self?.wanted.lockScreen == true { self?.dismissKeyboard() }
            }
        })
        // A window that comes up while locked is behind the lock screen too.
        observers.append(center.addObserver(forName: UIWindow.didBecomeVisibleNotification, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.keepUnheard() }
        })
    }

    /// The app's first view is in its window: what's wanted by now goes up at once.
    func attach(_ scene: UIWindowScene) {
        guard self.scene !== scene else { return }
        discard()
        self.scene = scene
        show(lockScreen: wanted.lockScreen, cover: wanted.cover)
    }

    func show(lockScreen: Bool, cover: Bool) {
        wanted = (lockScreen, cover)
        guard let scene = scene ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        if [lockWindow, coverWindow].contains(where: { $0 != nil && $0?.windowScene !== scene }) { discard() }
        if cover, coverWindow == nil {
            rememberAppWindow(scene)
            coverWindow = makeCover(scene)
            // Takes the keyboard out of the app switcher's picture: it goes with the key window.
            coverWindow?.makeKey()
        }
        if lockScreen {
            if lockWindow == nil, let lock {
                rememberAppWindow(scene)
                dismissKeyboard()
                let page = UIHostingController(rootView: AppLockScreen(lock: lock))
                page.view.accessibilityViewIsModal = true
                let window = AppLockWindow(windowScene: scene)
                window.windowLevel = .alert + 2
                window.rootViewController = page
                window.makeKeyAndVisible()
                window.layoutIfNeeded()
                lockWindow = window
                UIAccessibility.post(notification: .screenChanged, argument: nil)
            }
        } else if let window = lockWindow {
            window.isHidden = true
            lockWindow = nil
            UIAccessibility.post(notification: .screenChanged, argument: nil)
        }
        if !cover, let window = coverWindow {
            window.isHidden = true
            coverWindow = nil
        }
        if !lockScreen, !cover, scene.windows.contains(where: { $0.isKeyWindow && !($0 is AppLockWindow) }) == false {
            appWindow?.makeKey()
        }
        keepUnheard()
    }

    /// Windows made for a window scene that's gone show nothing: put away, to be made again.
    func discard() {
        lockWindow?.isHidden = true
        lockWindow = nil
        coverWindow?.isHidden = true
        coverWindow = nil
        appWindow = nil
    }

    /// While the lock screen is wanted, VoiceOver and Voice Control find nothing in any other window.
    private func keepUnheard() {
        if wanted.lockScreen {
            let scenes = scene.map { [$0] } ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            for window in scenes.flatMap(\.windows) where !(window is AppLockWindow) {
                if unheard.object(forKey: window) == nil {
                    unheard.setObject(NSNumber(value: window.accessibilityElementsHidden), forKey: window)
                }
                window.accessibilityElementsHidden = true
            }
        } else {
            for window in unheard.keyEnumerator().allObjects.compactMap({ $0 as? UIWindow }) {
                window.accessibilityElementsHidden = unheard.object(forKey: window)?.boolValue ?? false
            }
            unheard.removeAllObjects()
        }
    }

    private func rememberAppWindow(_ scene: UIWindowScene) {
        if let key = scene.windows.first(where: { $0.isKeyWindow && !($0 is AppLockWindow) }) { appWindow = key }
    }

    private func makeCover(_ scene: UIWindowScene) -> AppLockWindow {
        let page = UIHostingController(rootView: AppLockCover())
        page.view.backgroundColor = UIColor(LK.Canvas.card)
        let window = AppLockWindow(windowScene: scene)
        window.windowLevel = .alert + 3
        window.rootViewController = page
        window.isHidden = false
        window.layoutIfNeeded()
        return window
    }

    func dismissKeyboard() {
        for window in scene?.windows ?? [] { window.endEditing(true) }
    }
}

/// Tells App Lock which scene to put its windows on, as soon as the app's first view is in one.
private struct AppLockAnchor: UIViewRepresentable {
    let attached: () -> Void

    final class View: UIView {
        var attached: () -> Void = {}

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let scene = window?.windowScene else { return }
            (AppLockHost.windows)?.attach(scene)
            let attached = attached
            DispatchQueue.main.async { attached() }
        }
    }

    func makeUIView(context: Context) -> View {
        let view = View()
        view.isUserInteractionEnabled = false
        view.attached = attached
        return view
    }

    func updateUIView(_ view: View, context: Context) {}
}

/// The app's one set of windows.
@MainActor
enum AppLockHost {
    static var windows: AppLockWindows?
}
#endif

/// App Lock over everything in the app. Put once, at the root.
struct AppLocked: ViewModifier {
    @ObservedObject var lock: AppLock
    /// The lock screen's own window is up (or can be): until then the page is blank, so nothing shows first.
    @State private var attached = false

    func body(content: Content) -> some View {
        #if canImport(UIKit)
        content
            .background(AppLockAnchor { attached = true }.accessibilityHidden(true))
            .overlay {
                if lock.isLocked, !attached { LK.Canvas.page.ignoresSafeArea() }
            }
        #else
        content
        #endif
    }
}
