import Combine
import Foundation

// What's still on behind the lock screen (docs/app-lock.md): a call, something playing, a recording. Each can be
// stopped there without Face ID. Stopping only makes the phone quieter, and shows nothing.

@MainActor
final class AppLockStops: ObservableObject {
    static let shared = AppLockStops()

    enum Kind: CaseIterable, Identifiable {
        case call, sound, recording

        var id: Self { self }
        var title: String {
            switch self {
            case .call: return "End Call"
            case .sound: return "Stop Playing"
            case .recording: return "Stop Recording"
            }
        }
        var symbol: String {
            switch self {
            case .call: return "phone.down.fill"
            case .sound, .recording: return "stop.fill"
            }
        }
    }

    private struct Source {
        weak var owner: AnyObject?
        let stop: () -> Void
    }

    private var sources: [Kind: [ObjectIdentifier: Source]] = [:]
    /// What there is to stop, in the order the buttons are shown.
    @Published private(set) var kinds: [Kind] = []
    /// Goes up when a sound is stopped from the lock screen: the chat says no more of that reply.
    @Published private(set) var soundsStopped = 0

    /// `owner` started or finished something of this kind; `stop` ends it.
    func set(_ kind: Kind, on: Bool, by owner: AnyObject, stop: @escaping () -> Void) {
        sources[kind, default: [:]][ObjectIdentifier(owner)] = on ? Source(owner: owner, stop: stop) : nil
        refresh()
    }

    func stop(_ kind: Kind) {
        refresh()
        let stops = sources[kind]?.values.map(\.stop) ?? []
        sources[kind] = nil
        stops.forEach { $0() }
        if kind == .sound { soundsStopped += 1 }
        refresh()
    }

    /// Drops what went away without saying so.
    func refresh() {
        for kind in Kind.allCases { sources[kind] = sources[kind]?.filter { $0.value.owner != nil } }
        let now = Kind.allCases.filter { !(sources[$0]?.isEmpty ?? true) }
        if now != kinds { kinds = now }
    }
}
