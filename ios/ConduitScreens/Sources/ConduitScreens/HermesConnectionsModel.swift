import Combine
import ConduitProtocol
import ConduitStrings
import Foundation

/// What a saved Hermes connection's one-line summary is made of, as the
/// core's `hermesConnectionSummaryParts` has it: its kind, its host (empty
/// when the address has none), and whether its credentials travel
/// unencrypted, which the host decides by the core's rule. Both run the
/// cases in `packages/conduit_core/test/fixtures/hermes_connection_summary.json`.
public struct HermesConnectionSummaryParts: Equatable, Sendable {
  public let desktopGateway: Bool
  public let host: String
  public let plainHttp: Bool
}

public func hermesConnectionSummaryParts(_ connection: HermesConnectionDto)
  -> HermesConnectionSummaryParts
{
  HermesConnectionSummaryParts(
    desktopGateway: connection.mode == "desktop",
    // Dart's `Uri` lowercases a host, and drops an IPv6 address's brackets
    // as `URL` does.
    host: URL(string: connection.baseUrl)?.host?.lowercased() ?? "",
    plainHttp: connection.plainHttp)
}

/// "Desktop Gateway · host · Not encrypted", as the Flutter switcher's menu
/// sums up a connection (`hermesConnectionSummary`).
public func hermesConnectionSummary(_ connection: HermesConnectionDto, _ strings: ConduitStrings)
  -> String
{
  let parts = hermesConnectionSummaryParts(connection)
  var words = [parts.desktopGateway ? strings.hermesDesktopGateway : strings.hermesModeResponsesApi]
  if !parts.host.isEmpty { words.append(parts.host) }
  if parts.plainHttp { words.append(strings.hermesNotEncrypted) }
  return words.joined(separator: " · ")
}

/// The saved Hermes connections the drawer's pill switches between, as the
/// Flutter sidebar's `HermesConnectionHeaderSwitcher` shows them: the pill
/// names the connection in use, and shows only while there is another to
/// switch to. Read from `hermes.connections.list` once the Hermes history
/// first shows (`activate`), and again on `hermes.changed` and on a
/// reconnect. A switch goes straight to the host
/// (`hermes.connections.activate`); the pill names the pick until it has
/// answered, and the connection still in use if it failed.
@MainActor
public final class HermesConnectionsModel: ObservableObject {
  @Published public private(set) var connections: [HermesConnectionDto] = []
  /// The connection in use, as the host last said.
  @Published public private(set) var activeId: String?
  /// Picked here, and the host has not yet answered.
  @Published public private(set) var picked: String?
  /// A switch did not happen; the screen clears it once said.
  @Published public var switchFailed = false

  /// A pick made here is on its way to the host, which acts by session id
  /// on whichever connection it has in use: what is listed is the last
  /// connection's, and must not be acted on meanwhile.
  public var onSwitching: (() -> Void)?
  /// Another connection came into use, picked here or elsewhere, or a pick
  /// made here ended without one: what is listed is read for the connection
  /// in use now. Told once the last pick on its way has ended.
  public var onSwitched: (() -> Void)?

  private let client: ScreenHostClient?
  private var watching: AnyObject?
  private var active = false
  private var picks = 0
  /// Picks the host has not yet answered.
  private var onTheirWay = 0
  /// One of them failed: what is in use is read once they have all ended.
  private var unsure = false

  private var sent = 0
  private var shownAnswer = 0
  private var listing: Task<Void, Never>?
  private var listAgain = false

  public init(client: ScreenHostClient?) {
    self.client = client
    watching = client?.watch { [weak self] event in self?.take(event) }
  }

  /// The connection the pill names: the pick on its way, else the one in
  /// use.
  public var current: HermesConnectionDto? {
    let id = picked ?? activeId
    return connections.first { $0.id == id }
  }

  /// The pill shows: there is another connection to switch to.
  public var offered: Bool { connections.count >= 2 && current != nil }

  /// The Hermes history shows: the connections are read the first time.
  public func activate() {
    guard !active else { return }
    active = true
    if client?.state == .connected { relist() }
  }

  private func take(_ event: HostConnectionEvent) {
    guard active else { return }
    switch event {
    case .connected, .event(_, .success(.hermesChanged)):
      relist()
    default:
      break
    }
  }

  /// Makes connection `id` the one in use. A pick made after it wins. The
  /// switch has ended once every pick on its way has: an older one may
  /// still reach the host after a later one failed.
  public func choose(_ id: String) async {
    guard let client, id != (picked ?? activeId) else { return }
    picks += 1
    let pick = picks
    picked = id
    onTheirWay += 1
    onSwitching?()
    sent += 1
    let request = sent
    do {
      let answer = try await client.call(Methods.HermesConnectionsActivate.self, HermesRef(id: id))
      show(answer, answering: request)
    } catch {
      // Said for the last pick only: an older one was given up for it. The
      // pill stops naming what was refused, and it can be picked again.
      if pick == picks {
        switchFailed = true
        picked = nil
      }
      unsure = true
    }
    onTheirWay -= 1
    guard onTheirWay == 0 else { return }
    picked = nil
    if unsure {
      unsure = false
      // Which one is in use now is the host's to say.
      relist()
    } else {
      listIfAsked()
    }
    onSwitched?()
  }

  // MARK: Listing

  /// Lists once the changes that arrive now have all arrived, or once more
  /// after the list on its way.
  private func relist() {
    guard client != nil else { return }
    listAgain = true
    listIfAsked()
  }

  /// Not while a pick is on its way: a list sent then could still see the
  /// last connection in use, and answer after the pick as the later word.
  /// The pick's end lists what was asked meanwhile.
  private func listIfAsked() {
    guard listAgain, listing == nil, onTheirWay == 0 else { return }
    listing = Task {
      while listAgain, onTheirWay == 0 {
        listAgain = false
        await listOnce()
      }
      listing = nil
    }
  }

  /// Waits for the list on its way, and any it asks for after it.
  public func settled() async {
    while let listing { await listing.value }
  }

  private func listOnce() async {
    guard let client else { return }
    sent += 1
    let request = sent
    // A failed read keeps what was listed: the pill names what it last knew.
    guard let answer = try? await client.call(Methods.HermesConnectionsList.self) else { return }
    show(answer, answering: request)
  }

  private func show(_ answer: HermesConnections, answering request: Int) {
    guard request > shownAnswer else { return }
    shownAnswer = request
    let before = activeId
    if connections != answer.connections { connections = answer.connections }
    if activeId != answer.activeId { activeId = answer.activeId }
    // With a pick on its way, the switch's end tells.
    if onTheirWay == 0, let before, before != answer.activeId { onSwitched?() }
  }
}
