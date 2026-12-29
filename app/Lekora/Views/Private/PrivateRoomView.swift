import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// The way into Private and out again. Present it full screen (`.privateRoom`): it asks for the private PIN (or
// has one chosen) and shows the Private page. Leaving Lekora, a lost connection or another phone changing the PIN
// locks it at once and leaves only the PIN screen; the PIN brings back where you were. Lock, Back and Cancel
// close it.

/// A private project to make as soon as Private is open (chosen in the ordinary New Project sheet).
struct PrivateNewProject: Equatable {
    var name: String
    var goal: String = ""
    var icon: String? = nil
    /// "New Project from This Chat": that chat is copied in. The original stays where it was.
    var chat: ProjectChatRef? = nil

    static func == (a: PrivateNewProject, b: PrivateNewProject) -> Bool {
        a.name == b.name && a.goal == b.goal && a.icon == b.icon && a.chat?.session_id == b.chat?.session_id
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
                    PrivateRoomView(client: client.privateClient, host: PrivateHost(client), creating: wanted.creating,
                                    instanceId: client.savedHost?.instanceId) {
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
    /// Whose Private: the side menu out over it starts on this instance.
    var instanceId: String? = nil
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
    /// Where you were when it locked by itself. Only places, by id: nothing said or typed is kept.
    @State private var resume: [PrivateRoute] = []
    /// The chats on the way with nothing said in them, and their project: a lock makes the client forget them.
    @State private var newChats: [String: String] = [:]
    /// The tab each project on the way is showing, so the PIN brings that back too.
    @State private var tabs: [String: PrivateProjectPage.Tab] = [:]
    /// Locked by itself once: the connection may still be on its way back.
    @State private var returning = false
    /// The project asked for is made once, however often the PIN is typed.
    @State private var made = false
    /// The side menu, over Private's first page (docs/multiple-instances.md, "The side menu").
    @Environment(\.sideMenuElsewhere) private var sideMenu
    @State private var menuOpen = false
    @State private var menuPull = SideMenuPull()

    var body: some View {
        content
            .privateTyping()
            .privateSurface()
            .accessibilityHidden(menuOpen)
            .overlay {
                // Only once the PIN is in: never on its screen, and gone when Private locks.
                if stage == .open, let sideMenu {
                    sideMenu.menu($menuOpen, menuPull, instanceId) { leave() }
                }
            }
            .task { await ask() }
            // Locked from outside (disconnected, another phone's PIN change): nothing private stays on screen.
            .onChange(of: client.unlocked) { was, now in if was && !now && stage == .open { lockAway() } }
            .onChange(of: path) {
                if !path.isEmpty { putMenuAway() }
                noteNewChats()
                forgetTabs()
            }
            // Gone by any other way (the screen under it was taken down): locked all the same.
            .onDisappear { client.lock() }
            #if os(iOS)
            // Covered in the app switcher, sheets and all; locked once Lekora is left.
            .onReceive(NotificationCenter.default.publisher(for: UIScene.willDeactivateNotification)) { _ in
                noteNewChats()
                PrivateCover.shared.show()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIScene.didEnterBackgroundNotification)) { _ in
                // Held a moment longer on the way back, so nothing that was open shows while it goes.
                PrivateCover.shared.lingers = true
                lockAway()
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
                PrivatePinScreen(.enter(unlock: unlock), wait: wait, done: opened, cancel: leave)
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
                    .sideMenuEdge(isOpen: $menuOpen, pull: menuPull,
                                  enabled: sideMenu != nil && path.isEmpty && !menuOpen && !making)
                    .navigationDestination(for: PrivateRoute.self) { route in
                        switch route {
                        case .project(let id):
                            PrivateProjectPage(client: client, host: host, projectId: id, path: $path,
                                               tab: Binding(get: { tabs[id] ?? .chats }, set: { tabs[id] = $0 }))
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
                Button("Erase and Choose a New PIN", role: .destructive) {
                    resume = []  // it's all going
                    newChats = [:]
                    tabs = [:]
                    stage = .erase
                }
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

    /// Just back from another app the connection can still be coming up, so that's waited for.
    private func unlock(_ pin: String) async -> PrivatePinOutcome {
        var tries = 0
        while true {
            let outcome = await client.pinAnswer { try await client.unlock(pin) }
            guard returning, outcome == .failed(PrivateError.disconnected.reason), tries < 40 else { return outcome }
            tries += 1
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return outcome }
        }
    }

    private func opened() {
        guard client.unlocked else { return lockAway() }
        for case .chat(let id) in resume {
            if let project = newChats[id] { client.resumeNewChat(id, in: project) }
        }
        path = resume
        resume = []
        returning = false
        stage = .open
        Task {
            try? await client.refresh()  // the page says so, and offers Try Again, when it can't
            guard let creating, !made else { return }
            made = true
            making = true
            defer { making = false }
            do {
                let project = try await client.createProject(name: creating.name, goal: creating.goal,
                                                             icon: creating.icon)
                path = [.project(project.project_id)]
                if let chat = creating.chat {
                    try await client.copyChat(sessionId: chat.session_id, of: chat.profile_id, into: project.project_id)
                }
            } catch {
                toast = LKToast(text: PrivateWords.reason(error))
            }
        }
    }

    private func noteNewChats() {
        guard client.unlocked else { return }
        for case .chat(let id) in path {
            newChats[id] = client.isNew(id) ? client.projectId(of: id) : nil
        }
    }

    /// A project gone back from opens on Chats again, as an ordinary one does. A lock isn't going back.
    private func forgetTabs() {
        guard stage == .open, client.unlocked else { return }
        tabs = tabs.filter { path.contains(.project($0.key)) }
    }

    private func putMenuAway() {
        menuOpen = false
        menuPull.shown = nil
    }

    /// Cancel, Back and Lock.
    private func leave() {
        guard !left else { return }
        left = true
        client.lock()
        close()
    }

    /// Left for another app, or locked from outside: everything private goes at once, and the PIN screen is what
    /// there is to come back to.
    private func lockAway() {
        PrivateLinks.dismiss()
        client.lock()
        guard !left else { return }
        returning = true
        var now = Transaction()
        now.disablesAnimations = true
        withTransaction(now) {
            putMenuAway()
            switch stage {
            case .open:
                resume = path
                path = []
                making = false
                toast = nil
                stage = .enter(wait: 0, canReset: false)
            case .erase:
                stage = .enter(wait: 0, canReset: true)
            default:
                break
            }
        }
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

    #if canImport(UIKit)
    private static weak var question: UIAlertController?
    #endif

    /// Private is locking: the question, with its address, goes too.
    static func dismiss() {
        #if canImport(UIKit)
        question?.dismiss(animated: false)
        question = nil
        #endif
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
        self.question = question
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
    /// Set when Private locked behind the cover: it stays a moment, while what was open is taken down.
    var lingers = false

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
            Task { @MainActor in
                if self?.lingers == true {
                    try? await Task.sleep(for: .milliseconds(350))
                    // Left again meanwhile: the cover stays.
                    guard UIApplication.shared.applicationState == .active else { return }
                }
                self?.hide()
            }
        }
    }

    func hide() {
        window?.isHidden = true
        window = nil
        lingers = false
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
