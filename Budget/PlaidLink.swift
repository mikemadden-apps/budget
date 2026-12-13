import LinkKit
import UIKit

/// Opens Plaid Link (Plaid's sign-in-to-your-bank screen).
@MainActor
final class PlaidLinkPresenter {
    static let shared = PlaidLinkPresenter()
    private var session: PlaidLinkSession?

    private final class Once {
        var done = false
    }

    enum LinkProblem: LocalizedError {
        case noWindow, failed(String)
        var errorDescription: String? {
            switch self {
            case .noWindow: return "Couldn't show Plaid's screen. Try again."
            case .failed(let m): return m
            }
        }
    }

    /// Returns the public token, or nil if you closed Link without finishing.
    /// Pass `reconnectToken` (an existing access token) to fix a broken login
    /// without using up another of Plaid's free Trial slots.
    func open(reconnectToken: String? = nil) async throws -> String? {
        guard let client = PlaidClient.fromKeychain() else { throw SyncEngine.LinkError.noKeys }
        let linkToken = try await client.createLinkToken(accessToken: reconnectToken)
        let once = Once()
        defer { session = nil }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String?, Error>) in
            let config = LinkTokenConfiguration(
                token: linkToken,
                onSuccess: { success in
                    guard !once.done else { return }
                    once.done = true
                    cont.resume(returning: success.publicToken)
                },
                onExit: { exit in
                    guard !once.done else { return }
                    once.done = true
                    if let error = exit.error {
                        cont.resume(throwing: LinkProblem.failed(error.localizedDescription))
                    } else {
                        cont.resume(returning: nil)
                    }
                },
                onEvent: { _ in },
                onLoad: {}
            )
            do {
                let s = try Plaid.createPlaidLinkSession(configuration: config)
                self.session = s
                guard let top = SharingPresenter.topController() else {
                    once.done = true
                    cont.resume(throwing: LinkProblem.noWindow)
                    return
                }
                s.open(using: .viewController(top))
            } catch {
                once.done = true
                cont.resume(throwing: error)
            }
        }
    }
}
