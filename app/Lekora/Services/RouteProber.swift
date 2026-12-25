import Foundation

public struct RouteProbeResult: Equatable {
    public let winningURL: URL
    public let roundTripMilliseconds: Double
}

public enum RouteProberError: Error, LocalizedError {
    case noEndpointsProvided
    case allEndpointsFailed
    case timeout
    /// A host answered with a different certificate than the one pinned at pairing.
    case certificateMismatch

    public var errorDescription: String? {
        switch self {
        case .noEndpointsProvided:
            return "Lekora has no address for your Hermes instance. Pair again with a new code."
        case .allEndpointsFailed:
            return "Couldn't reach your Hermes instance. Check your network or Tailscale."
        case .timeout:
            return "Your Hermes instance didn't answer in time."
        case .certificateMismatch:
            return "What answered isn't the Hermes instance this iPhone was paired with: its security certificate doesn't match. If you reinstalled Lekora on your Hermes instance, pair again with a new code."
        }
    }
}

public actor RouteProber {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    /// Races multiple candidate WebSocket endpoints in parallel and returns the first verified reachable route.
    /// The first to answer wins, so a long limit costs nothing on a good network; it's for slow links where
    /// each round trip takes about a second (in-flight Wi-Fi, satellite; owner's report, 2026-11-22). Opening
    /// a TLS WebSocket and answering a ping takes about four round trips, so 3 seconds always failed there.
    public static let defaultTimeout: Double = 15.0

    public func probeFastest(endpoints: [String], timeoutSeconds: Double = RouteProber.defaultTimeout) async throws -> RouteProbeResult {
        guard !endpoints.isEmpty else {
            throw RouteProberError.noEndpointsProvided
        }

        let urls = endpoints.compactMap { URL(string: $0) }
        guard !urls.isEmpty else {
            throw RouteProberError.noEndpointsProvided
        }

        return try await withThrowingTaskGroup(of: RouteProbeResult.self) { group in
            for url in urls {
                group.addTask {
                    try await self.probeSingle(url: url, timeoutSeconds: timeoutSeconds)
                }
            }

            // A failed probe must not stop the race; keep waiting for the others.
            var certificateRejected = false
            while true {
                do {
                    guard let winner = try await group.next() else { break }
                    group.cancelAll()
                    return winner
                } catch {
                    if Self.isCertificateRejection(error) { certificateRejected = true }
                    continue
                }
            }

            // A pinned session knows whether it actually refused a certificate; error codes
            // alone can't tell that apart from a host that is down or a cancelled attempt.
            if let pinned = session.delegate as? PinnedTLSDelegate {
                certificateRejected = pinned.didRejectCertificate
            }
            throw certificateRejected ? RouteProberError.certificateMismatch : RouteProberError.allEndpointsFailed
        }
    }

    /// A pinned session cancels the TLS challenge when the certificate doesn't match the pin.
    static func isCertificateRejection(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .cancelled, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
             .serverCertificateHasBadDate, .serverCertificateNotYetValid, .secureConnectionFailed:
            return true
        default:
            return false
        }
    }

    private func probeSingle(url: URL, timeoutSeconds: Double) async throws -> RouteProbeResult {
        let startTime = CFAbsoluteTimeGetCurrent()
        let wsTask = session.webSocketTask(with: url)
        wsTask.resume()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (rawContinuation: CheckedContinuation<RouteProbeResult, Error>) in
                // Timeout, ping reply and cancellation can all fire; only the first may resume.
                let continuation = ResumeOnce(rawContinuation)
                let timeoutTask = Task {
                    try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                    wsTask.cancel(with: .goingAway, reason: nil)
                    continuation.resume(throwing: RouteProberError.timeout)
                }

                wsTask.sendPing { error in
                    timeoutTask.cancel()
                    let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0

                    if let error = error {
                        wsTask.cancel(with: .goingAway, reason: nil)
                        continuation.resume(throwing: error)
                    } else {
                        // Successfully verified socket communication
                        continuation.resume(returning: RouteProbeResult(winningURL: url, roundTripMilliseconds: elapsedMs))
                    }
                }
            }
        } onCancel: {
            wsTask.cancel(with: .goingAway, reason: nil)
        }
    }
}

private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<RouteProbeResult, Error>?

    init(_ continuation: CheckedContinuation<RouteProbeResult, Error>) {
        self.continuation = continuation
    }

    private func take() -> CheckedContinuation<RouteProbeResult, Error>? {
        lock.lock()
        defer { lock.unlock() }
        let taken = continuation
        continuation = nil
        return taken
    }

    func resume(returning value: RouteProbeResult) { take()?.resume(returning: value) }
    func resume(throwing error: Error) { take()?.resume(throwing: error) }
}
