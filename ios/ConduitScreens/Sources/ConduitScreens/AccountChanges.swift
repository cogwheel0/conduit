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

  /// Whether the last change was for certain to another account, or to none:
  /// not only in doubt, as while the host can't say.
  var certain: Bool { inCharge?.certain ?? false }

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
/// name, its address, a connection. The host's word for who is in charge
/// (`inCharge`) stays the same then. What is in doubt counts as another
/// account: nothing kept for one may show in another's.
@MainActor
private final class AccountInCharge {
  private final class Token {}

  private static let known = NSMapTable<AnyObject, AccountInCharge>.weakToWeakObjects()

  static func of(_ client: ScreenHostClient) -> AccountInCharge {
    if let one = known.object(forKey: client) { return one }
    let one = AccountInCharge(client)
    known.setObject(one, forKey: client)
    return one
  }

  private(set) var count = 0
  private(set) var certain = false
  private weak var client: ScreenHostClient?
  private var watching: AnyObject?
  private var watchers: [(token: () -> Token?, onChange: () -> Void)] = []
  /// The host's word for who is in charge, the last it gave. Nil before that.
  private var inCharge: String?
  /// Whether the list couldn't be read since.
  private var inDoubt = false
  private var activeId: String?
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
    if inCharge == nil || inDoubt {
      if reading == nil { read() }
      await reading?.value
    }
    return activeId
  }

  private func take(_ event: HostConnectionEvent) {
    switch event {
    case .connected:
      // The host does not repeat a change made while the session was down.
      // Where nobody was known to be in charge, there is nothing to compare.
      if inCharge == nil, count > 0 { changed() }
      read()
    case .event(_, .success(.accountsChanged(let changed))):
      // Newer than a list on its way.
      reads += 1
      reading = nil
      learn(changed.inCharge, activeId: changed.activeAccountId)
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
      if inCharge == nil {
        inCharge = list.inCharge.isEmpty ? nil : list.inCharge
        activeId = list.activeAccountId
      } else {
        learn(list.inCharge, activeId: list.activeAccountId)
      }
    case .failure(let error):
      // A session lost meanwhile: read again with the next one.
      let lost = client?.state != .connected || (error as? RpcError)?.code == .daemonUnavailable
      // Counted once: the next word that can be read tells the rest.
      guard inCharge != nil, !inDoubt, !lost else { return }
      inDoubt = true
      activeId = nil
      changed()
    }
  }

  private func learn(_ word: String, activeId: String?) {
    self.activeId = activeId
    inDoubt = false
    let same = !word.isEmpty && word == inCharge
    let certain = !word.isEmpty && inCharge != nil
    inCharge = word.isEmpty ? nil : word
    if !same { changed(certain: certain) }
  }

  private func changed(certain: Bool = false) {
    count += 1
    self.certain = certain
    watchers.removeAll { $0.token() == nil }
    for watcher in watchers where watcher.token() != nil { watcher.onChange() }
  }
}
