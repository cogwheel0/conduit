import ConduitProtocol
import Foundation

/// Tells whether another account is in charge now than when something was
/// kept or asked for, and `onChange` as soon as one is. The host does not tie
/// a client's requests to one account, so a request that follows another (Move
/// after New Folder) goes only while the count is what it was when the first
/// began.
@MainActor
final class AccountChanges {
  /// Counts the changes: the same number, the same account.
  var count: Int { inCharge?.count ?? 0 }

  private let inCharge: AccountInCharge?
  private var watching: AnyObject?

  init(_ client: ScreenHostClient?, onChange: (() -> Void)? = nil) {
    inCharge = client.map(AccountInCharge.of)
    if let onChange { watching = inCharge?.watch(onChange) }
  }

  /// The Open WebUI account in use, asked for if it is not known yet.
  func activeAccountId() async -> String? { await inCharge?.activeAccountId() }
}

/// Who is in charge, one for all that watch a client.
///
/// `accounts.changed` comes for less than another account too: a server's new
/// name, its address, a connection. Its own content, the active account's id,
/// tells only some of it, so for the same id the list is read and compared.
/// What is in doubt counts as another account: nothing kept for one may show
/// in another's.
@MainActor
private final class AccountInCharge {
  private struct Owner: Equatable {
    var activeId: String?
    var chats: PrimaryAccount
    var libreChatId: String?
    var signedIn: Bool
    /// The same server entry can be signed in to as somebody else.
    var email: String?

    init(_ list: AccountList) {
      activeId = list.activeAccountId
      chats = list.primary
      if chats == .openWebUi {
        let account = list.accounts.first { $0.id == list.activeAccountId }
        signedIn = account?.hasSession ?? false
        email = account?.user?.email
      } else {
        libreChatId = list.activeLibreChatAccountId
        let account = list.libreChatAccounts.first { $0.id == list.activeLibreChatAccountId }
        signedIn = account?.hasSession ?? false
        email = account?.user?.email
      }
    }
  }

  private final class Token {}

  private static let known = NSMapTable<AnyObject, AccountInCharge>.weakToWeakObjects()

  static func of(_ client: ScreenHostClient) -> AccountInCharge {
    if let one = known.object(forKey: client) { return one }
    let one = AccountInCharge(client)
    known.setObject(one, forKey: client)
    return one
  }

  private(set) var count = 0
  private weak var client: ScreenHostClient?
  private var watching: AnyObject?
  private var watchers: [(token: () -> Token?, onChange: () -> Void)] = []
  /// Nil while it is not known.
  private var owner: Owner?
  /// The active id the last change came with: a list that names another is of
  /// another change, whose event is still to come.
  private var announced: String??
  private var reading: Task<Void, Never>?
  private var reads = 0

  private init(_ client: ScreenHostClient) {
    self.client = client
    watching = client.watch { [weak self] in self?.take($0) }
    read()
  }

  func watch(_ onChange: @escaping () -> Void) -> AnyObject {
    let token = Token()
    watchers.append(({ [weak token] in token }, onChange))
    return token
  }

  func activeAccountId() async -> String? {
    if owner == nil, reading == nil { read() }
    if owner == nil { await reading?.value }
    return owner?.activeId
  }

  private func take(_ event: HostConnectionEvent) {
    switch event {
    case .connected:
      // The host does not repeat a change made while the session was down.
      // After one whose list was never read, there is nothing to compare with.
      if owner == nil, count > 0 { change(to: nil) }
      read()
    case .event(_, .success(.accountsChanged(let changed))):
      // No active id can also be one LibreChat account after another.
      if changed.activeAccountId == nil || changed.activeAccountId != owner?.activeId {
        change(to: nil)
        announced = .some(changed.activeAccountId)
      }
      read()
    default:
      break
    }
  }

  private func read() {
    reads += 1
    let read = reads
    reading = Task { [weak self, weak client] in
      let answer: Result<AccountList, Error>
      do {
        guard let client else { return }
        answer = .success(try await client.call(Methods.AccountsList.self))
      } catch {
        answer = .failure(error)
      }
      guard let self, read == self.reads else { return }
      self.reading = nil
      self.compare(answer)
    }
  }

  private func compare(_ answer: Result<AccountList, Error>) {
    switch answer {
    case .success(let list):
      let found = Owner(list)
      if let owner {
        if owner != found { change(to: found) }
      } else if announced == nil || announced == .some(list.activeAccountId) {
        owner = found
        announced = nil
      }
    case .failure(let error):
      // A session lost meanwhile: read again with the next one.
      let lost = client?.state != .connected || (error as? RpcError)?.code == .daemonUnavailable
      if owner != nil, !lost { change(to: nil) }
    }
  }

  private func change(to next: Owner?) {
    owner = next
    announced = nil
    count += 1
    watchers.removeAll { $0.token() == nil }
    for watcher in watchers where watcher.token() != nil { watcher.onChange() }
  }
}
