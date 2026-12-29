import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// The way into Private and out again. Present it full screen (`.privateRoom`): it asks for the private PIN (or
// has one chosen), shows the Private page, and closes itself the moment Private locks: Lock, Back, leaving
// Lekora, a lost connection, or another phone changing the PIN.

/// A private project to make as soon as Private is open (chosen in the ordinary New Project sheet).
struct PrivateNewProject: Equatable {
    var name: String
    var goal: String = ""
    /// "New Project from This Chat": that chat is copied in. The original stays where it was.
    var chat: ProjectChatRef? = nil

    static func == (a: PrivateNewProject, b: PrivateNewProject) -> Bool {
        a.name == b.name && a.goal == b.goal && a.chat?.session_id == b.chat?.session_id
    }
}

/// Why Private is being opened. Set it to open the room; it goes back to nil when the room closes.
struct PrivateRoomRequest: Identifiable {
    let id = UUID()
    /// Whose Private: the side menu has one per instance.
    var instanceId: String? = nil
    var creating: PrivateNewProject? = nil
}

extension View {
    /// Shows Private over everything while `request` is set.
    func privateRoom(_ request: Binding<PrivateRoomRequest?>, onDismiss: (() -> Void)? = nil,
                     gateway: @escaping (PrivateRoomRequest) -> GatewayClient?) -> some View {
        let room = { (wanted: PrivateRoomRequest) in
            Group {
                if let client = gateway(wanted) {
                    PrivateRoomView(client: client.privateClient, host: PrivateHost(client), creating: wanted.creating) {
                        request.wrappedValue = nil
                    }
                } else {
                    Color.clear.onAppear { request.wrappedValue = nil }  // that instance was forgotten
                }
            }
        }
        #if os(iOS)
        return fullScreenCover(item: request, onDismiss: onDismiss, content: room)
        #else
        return sheet(item: request, onDismiss: onDismiss, content: room)
        #endif
    }
}

struct PrivateRoomView: View {
    @ObservedObject var client: PrivateClient
    let host: PrivateHost
    var creating: PrivateNewProject? = nil
    let close: () -> Void

    private enum Stage: Equatable {
        case asking
        case failed(String)
        case enter(wait: Int, canReset: Bool)
        /// The first PIN.
        case choose
        /// A forgotten one: a new PIN, and everything private erased.
        case erase
        case open
    }

    @State private var stage = Stage.asking
    @State private var path: [PrivateRoute] = []
    @State private var confirmingErase = false
    @State private var making = false
    @State private var toast: LKToast?
    /// Closing already: nothing closes it twice.
    @State private var left = false

    var body: some View {
        content
            .privateTyping()
            .privateSurface()
            .task { await ask() }
            // Locked from outside (disconnected, another phone's PIN change): nothing stays on screen.
            .onChange(of: client.unlocked) { was, now in if was && !now && stage == .open { shut() } }
            // Gone by any other way (the screen under it was taken down): locked all the same.
            .onDisappear { client.lock() }
            #if os(iOS)
            // Covered in the app switcher, sheets and all; locked once Lekora is left.
            .onReceive(NotificationCenter.default.publisher(for: UIScene.willDeactivateNotification)) { _ in
                PrivateCover.shared.show()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIScene.didEnterBackgroundNotification)) { _ in
                client.lock()
                shut()
            }
            #endif
    }

    @ViewBuilder
    private var content: some View {
        switch stage {
        case .asking:
            waiting { LKLoading() }
        case .failed(let words):
            waiting { LKEmpty.failed("Couldn’t Open Private", words) { Task { await ask() } } }
        case .enter(let wait, let canReset):
            // Under the screen, not inset into it: a navigation stack doesn't make room for that.
            VStack(spacing: 0) {
                PrivatePinScreen(.enter(unlock: { pin in await client.pinAnswer { try await client.unlock(pin) } }),
                                 wait: wait, done: opened, cancel: leave)
                if canReset { forgot }
            }
            .background(LK.Canvas.page.ignoresSafeArea())
        case .choose:
            PrivatePinScreen(.choose(save: { pin in await client.pinAnswer { try await client.setPin(pin) } }),
                             done: opened, cancel: leave)
        case .erase:
            PrivatePinScreen(.choose(save: { pin in
                await client.pinAnswer { try await client.resetPinErasingEverything(to: pin) }
            }), done: opened, cancel: leave)
        case .open:
            NavigationStack(path: $path) {
                PrivateHomeView(client: client, host: host, path: $path, leave: leave)
                    .navigationDestination(for: PrivateRoute.self) { route in
                        switch route {
                        case .project(let id):
                            PrivateProjectPage(client: client, host: host, projectId: id, path: $path)
                        case .chat(let id):
                            PrivateChatScreen(client: client, host: host, chatId: id)
                        }
                    }
            }
            .lkToast($toast)
            .overlay { if making { LKBlockingProgress("Making your private project…") } }
        }
    }

    private func waiting<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        NavigationStack {
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(LK.Canvas.page.ignoresSafeArea())
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: leave) }
                }
        }
    }

    /// Only on a phone that was just paired. The wire erases everything then, so it says so first.
    private var forgot: some View {
        Button("Forgot your PIN? Start Over…") { confirmingErase = true }
            .font(LK.Typography.subheadline.weight(.semibold))
            .foregroundStyle(LK.Palette.danger)
            .frame(maxWidth: .infinity, minHeight: 44)
            .confirmationDialog("Erase everything private?", isPresented: $confirmingErase, titleVisibility: .visible) {
                Button("Erase and Choose a New PIN", role: .destructive) { stage = .erase }
            } message: {
                Text("Every private project, chat and file is deleted for good. It can’t be undone.")
            }
    }

    private func ask() async {
        guard stage != .open else { return }
        stage = .asking
        // Always the PIN, even if the room was taken down without locking.
        await client.lock().value
        do {
            let state = try await client.refreshPinState()
            stage = state.pin_set ? .enter(wait: state.wait_seconds, canReset: state.can_reset) : .choose
        } catch {
            stage = .failed(PrivateWords.reason(error))
        }
    }

    private func opened() {
        guard client.unlocked else { return shut() }
        stage = .open
        Task {
            try? await client.refresh()  // the page says so, and offers Try Again, when it can't
            guard let creating else { return }
            making = true
            defer { making = false }
            do {
                let project = try await client.createProject(name: creating.name, goal: creating.goal)
                path = [.project(project.project_id)]
                if let chat = creating.chat {
                    try await client.copyChat(sessionId: chat.session_id, of: chat.profile_id, into: project.project_id)
                }
            } catch {
                toast = LKToast(text: PrivateWords.reason(error))
            }
        }
    }

    /// Cancel, Back and Lock.
    private func leave() {
        guard !left else { return }
        left = true
        client.lock()
        close()
    }

    /// It locked by itself: gone at once, with no animation showing what was there.
    private func shut() {
        guard !left else { return }
        left = true
        var now = Transaction()
        now.disablesAnimations = true
        withTransaction(now) { close() }
    }
}

extension View {
    /// Where private words are shown: nothing can be selected or shared, a copy stays on this iPhone for a minute,
    /// and a link asks before it leaves Private.
    func privateSurface() -> some View {
        environment(\.lkPrivateText, true)
            .environment(\.openURL, OpenURLAction { url in
                guard LKLinks.opens(url) else { return .discarded }
                PrivateLinks.ask(url)
                return .handled
            })
    }

    /// For private words typed outside the room (the New Project sheet): covered while Lekora isn't in front, and
    /// `gone` clears them once it's left.
    func privateLeaving(_ on: Bool, center: NotificationCenter = .default, gone: @escaping () -> Void) -> some View {
        #if os(iOS)
        onReceive(center.publisher(for: UIScene.willDeactivateNotification)) { _ in
            if on { PrivateCover.shared.show() }
        }
        .onReceive(center.publisher(for: UIScene.didEnterBackgroundNotification)) { _ in
            if on { gone() }
        }
        #else
        self
        #endif
    }
}

/// A link in Private opens another app, which keeps it in its history: it asks first. UIKit's question, so it
/// shows over whatever is up, sheets too.
@MainActor
enum PrivateLinks {
    static let title = "Open this link?"

    static func words(_ url: URL) -> String {
        url.absoluteString + "\n\nIt opens outside Private, and can stay in that app’s history."
    }

    static func ask(_ url: URL) {
        guard LKLinks.opens(url) else { return }
        #if canImport(UIKit)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        var top = scenes.compactMap(\.keyWindow).first?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        guard let top, !(top is UIAlertController) else { return }
        let question = UIAlertController(title: title, message: words(url), preferredStyle: .alert)
        question.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        question.addAction(UIAlertAction(title: "Open", style: .default) { _ in UIApplication.shared.open(url) })
        top.present(question, animated: true)
        #endif
    }
}

#if os(iOS)
/// A plain page over everything (sheets too) while Lekora isn't in front, so the app switcher shows nothing
/// private. It takes itself away when Lekora is in front again.
@MainActor
final class PrivateCover {
    static let shared = PrivateCover()

    private var window: UIWindow?
    private var back: NSObjectProtocol?

    func show() {
        guard window == nil,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
        else { return }
        // The keyboard is above every window: it goes, with its suggestions.
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        let cover = UIWindow(windowScene: scene)
        cover.windowLevel = .alert + 50
        cover.rootViewController = UIHostingController(rootView: PrivateCoverPage())
        cover.isHidden = false
        window = cover
        back = NotificationCenter.default.addObserver(forName: UIScene.didActivateNotification, object: nil,
                                                      queue: .main) { [weak self] _ in
            Task { @MainActor in self?.hide() }
        }
    }

    func hide() {
        window?.isHidden = true
        window = nil
        if let back { NotificationCenter.default.removeObserver(back) }
        back = nil
    }
}

private struct PrivateCoverPage: View {
    var body: some View {
        LK.Canvas.page.ignoresSafeArea()
    }
}
#endif
