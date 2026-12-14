import ConduitProtocol
import Foundation

/// The account changes the host announces (`accounts.changed`), counted. The
/// host does not tie a client's requests to one account, so a request that
/// follows another (Move after New Folder) goes only while the count is
/// what it was when the first began.
@MainActor
final class AccountChanges {
  private(set) var count = 0
  private var watching: AnyObject?

  init(_ client: ScreenHostClient?) {
    watching = client?.watch { [weak self] event in
      if case .event(_, .success(.accountsChanged)) = event { self?.count += 1 }
    }
  }
}
