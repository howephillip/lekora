import Foundation
import LocalAuthentication
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

// What keeps the Vault to you (docs/vault.md): Face ID or the passcode to open it, a copy that stays on this
// iPhone and clears itself, and a plain cover over it in the app switcher. Each can be swapped out in tests.

// MARK: - Unlocking

enum VaultUnlock: Equatable {
    case unlocked
    /// You put the question away (or the phone did).
    case cancelled
    case failed
    /// Without a passcode there's nothing to check you against, so the Vault stays shut.
    case noPasscode
}

@MainActor
protocol VaultAuthenticating {
    func unlock(reason: String) async -> VaultUnlock
    /// Takes down the question, if one is up.
    func cancel()
}

/// Face ID or Touch ID, with the iPhone's passcode as the fallback (`deviceOwnerAuthentication`).
@MainActor
final class DeviceOwnerAuthentication: VaultAuthenticating {
    private var asking: LAContext?
    private var cancels = 0

    func unlock(reason: String) async -> VaultUnlock {
        // App Lock asks first (docs/app-lock.md): two questions at once would cancel each other.
        let before = cancels
        await AppLock.shared.otherPromptWillAsk()
        defer { AppLock.shared.otherPromptAnswered() }
        guard before == cancels else { return .cancelled }
        let context = LAContext()
        var problem: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &problem) else {
            return problem?.code == LAError.Code.passcodeNotSet.rawValue ? .noPasscode : .failed
        }
        asking = context
        defer { if asking === context { asking = nil } }
        do {
            return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) ? .unlocked : .failed
        } catch let error as LAError where [.userCancel, .appCancel, .systemCancel].contains(error.code) {
            return .cancelled
        } catch {
            return .failed
        }
    }

    func cancel() {
        cancels += 1
        asking?.invalidate()
        asking = nil
    }
}

#if targetEnvironment(simulator)
/// A simulator has no passcode: `LEKORA_VAULT_UNLOCKED=1` opens the Vault there, to look at it.
/// Not in any build for a phone.
@MainActor
final class SimulatorUnlocked: VaultAuthenticating {
    func unlock(reason: String) async -> VaultUnlock { .unlocked }
    func cancel() {}
}
#endif

@MainActor
enum VaultAuthentication {
    static func standard() -> VaultAuthenticating {
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["LEKORA_VAULT_UNLOCKED"] == "1" { return SimulatorUnlocked() }
        #endif
        return DeviceOwnerAuthentication()
    }
}

// MARK: - Copying

@MainActor
protocol VaultCopying {
    func copy(_ text: String)
}

#if canImport(UIKit)
/// Stays on this iPhone (no Universal Clipboard) and is gone after a minute.
struct VaultPasteboard: VaultCopying {
    static let lifetime: TimeInterval = 60
    var board: UIPasteboard = .general

    static func options(now: Date) -> [UIPasteboard.OptionsKey: Any] {
        [.localOnly: true, .expirationDate: now.addingTimeInterval(lifetime)]
    }

    func copy(_ text: String) {
        board.setItems([[UTType.utf8PlainText.identifier: text]], options: Self.options(now: Date()))
    }
}
#endif

// MARK: - Typing

#if canImport(UIKit)
extension View {
    /// Stops iOS offering to save what's typed here to Apple's Passwords: that would be a second copy of
    /// the Vault. Said of the user name and the password both.
    func vaultTyping() -> some View {
        textContentType(.oneTimeCode)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
    }
}
#endif

// MARK: - The app switcher

@MainActor
protocol VaultCovering {
    func show()
    func hide()
}

#if canImport(UIKit)
/// A plain window over everything, sheets and questions too, so the app switcher's picture shows nothing.
/// UIKit, so it's there at once: the picture is taken right after.
@MainActor
final class VaultWindowCover: VaultCovering {
    private var window: UIWindow?

    func show() {
        guard window == nil,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
        else { return }
        let page = UIViewController()
        page.view.backgroundColor = .systemBackground
        let lock = UIImageView(image: UIImage(systemName: "lock.fill",
                                              withConfiguration: UIImage.SymbolConfiguration(pointSize: 44, weight: .semibold)))
        lock.tintColor = .secondaryLabel
        lock.translatesAutoresizingMaskIntoConstraints = false
        page.view.addSubview(lock)
        NSLayoutConstraint.activate([lock.centerXAnchor.constraint(equalTo: page.view.centerXAnchor),
                                     lock.centerYAnchor.constraint(equalTo: page.view.centerYAnchor)])
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.rootViewController = page
        window.isHidden = false
        window.layoutIfNeeded()
        self.window = window
    }

    func hide() {
        window?.isHidden = true
        window = nil
    }
}
#endif
