import Combine
import ConduitProtocol
import CoreGraphics
import Foundation

/// What a Hermes session's row offers, in the order of the Flutter
/// sidebar's menu (`hermes_session_tile.dart`).
public enum HermesRowAction: Hashable, Sendable {
  case pin, unpin, archive, unarchive, hide, fork, rename, delete
}

/// The menu of `session`'s row: everything, but Pin on an archived one,
/// which Hermes would keep listing.
public func hermesRowActions(_ session: HermesSessionDto) -> [HermesRowAction] {
  var actions: [HermesRowAction] = []
  if !session.archived { actions.append(session.pinned ? .unpin : .pin) }
  actions += [session.archived ? .unarchive : .archive, .hide, .fork, .rename, .delete]
  return actions
}

/// What a session's row actions go to: the Hermes list, or the chat page
/// for its open session (`ChatPageHermesActions`). Each names the connection
/// the row was read from as its menu was made: a session of the same id on
/// another connection, in use by the time of the pick, is never the one
/// changed.
@MainActor
public protocol HermesRowActing: AnyObject {
  func setPinned(_ session: HermesSessionRef, _ pinned: Bool) async
  func setArchived(_ session: HermesSessionRef, _ archived: Bool) async
  func hide(_ session: HermesSessionRef) async
  func fork(_ session: HermesSessionRef) async
  func rename(_ session: HermesSessionRef, to title: String) async
  /// Asked once the person has confirmed it.
  func delete(_ session: HermesSessionRef) async
}

extension HermesSessionDto {
  /// The session and the connection it was read from, for a change to it.
  var ref: HermesSessionRef { HermesSessionRef(id: id, connection: connection) }
}

extension HermesSessionRef {
  func update(pinned: Bool? = nil, archived: Bool? = nil, hidden: Bool? = nil, unread: Bool? = nil)
    -> HermesSessionUpdate
  {
    HermesSessionUpdate(
      id: id, pinned: pinned, archived: archived, hidden: hidden, unread: unread, connection: connection)
  }

  func rename(_ title: String) -> HermesRename {
    HermesRename(id: id, title: title, connection: connection)
  }
}

/// An action on a session that did not happen, to say so.
public enum HermesActionFailure: Equatable, Sendable {
  /// Pin, archive or hide, or undoing one.
  case update
  case fork, rename, delete
  /// A pull to refresh failed with the list already shown.
  case refresh
  /// The server is set to Always use Tailscale, which isn't on.
  case refused(AlwaysRefusal)

  /// `base`, unless `error` is an Always refusal, which says so instead.
  public static func failed(_ base: HermesActionFailure, _ error: Error) -> HermesActionFailure {
    AlwaysRefusal(error).map { .refused($0) } ?? base
  }
}

/// What an action that did happen has to say: a hidden session is found in
/// Hermes settings, as the Flutter sidebar says.
public enum HermesActionNotice: Equatable, Sendable {
  case hidden
}

/// A session as a row draws it.
public struct HermesSessionLine: Equatable, Sendable {
  public let session: HermesSessionDto
  /// The session Flutter shows under the drawer: tinted.
  public let selected: Bool
  /// Picked here, and Flutter has not yet said how its opening went.
  public let opening: Bool
  /// A search hit, listed flat.
  public var inSearch = false

  /// The row's name, as the protocol gives it by the phone's rule; nil for
  /// the list's own word for an untitled chat.
  public var title: String? { session.listTitle }
  /// The pin shows on every pinned session, in Pinned too, as the Flutter
  /// sidebar's Hermes rows have it.
  public var showsPin: Bool { session.pinned }
  /// The spinner: opening, or a reply being written in it. No unread dot:
  /// the Flutter sidebar's Hermes rows draw none.
  public var busy: Bool { opening || session.running }
  public var actions: [HermesRowAction] { hermesRowActions(session) }
}

/// A bot as its row draws it, as Flutter's `HermesBotTile` does.
public struct HermesBotLine: Equatable, Sendable {
  public let bot: HermesBotDto
  /// One of its chats is the one Flutter shows under the drawer: tinted.
  public let selected: Bool
  /// Picked here, and Flutter has not yet said how its opening went.
  public let opening: Bool
  /// Its picture is read (`HermesSessionsModel.picture`); else its face is
  /// its shape in its colour.
  public let hasPicture: Bool

  public var title: String { bot.title }
  public var face: HermesBotFaceShape { hermesBotFace(bot.shape) }
  /// `0xrrggbb`.
  public var color: UInt32 { hermesBotFaceColor(bot.color) }
}

/// A Group Chat as its row draws it, as Flutter's `HermesRoomTile` does, with
/// the marks the Mac's row has (`room_row` in the Mac's sidebar).
public struct HermesRoomLine: Equatable, Sendable {
  public let room: HermesRoomDto
  /// The room Flutter shows under the drawer: tinted.
  public let selected: Bool
  /// Its first three bots' faces, in its order.
  public let faces: [HermesFace]

  public var title: String { room.name }
  /// Something was said since it was shown, or a bot waits for an answer:
  /// the unread dot and the stronger title, but not on the room showing,
  /// as the Mac marks it.
  public var unread: Bool { (room.unread || room.needsYou) && !selected }
  /// Its bots are at work: the spinner.
  public var working: Bool { room.working }
  public var needsYou: Bool { room.needsYou }
}

/// Whether the Hermes history offers Scheduled Agents: unless the server
/// says it has no jobs (`serverSaysJobs` nil while not known). The core's
/// `hermesJobsOffered`, mirrored, and kept in step with it by the shared
/// cases in `packages/conduit_core/test/fixtures/hermes_schedules_summary.json`.
func hermesJobsOffered(_ serverSaysJobs: Bool?) -> Bool { serverSaysJobs ?? true }

/// What the Scheduled Agents row says under its title: the core's
/// `hermesSchedulesSummary`, mirrored, and kept in step with it by the
/// shared cases in `hermes_schedules_summary.json`.
public struct HermesSchedulesSummary: Equatable, Sendable {
  public enum Kind: Equatable, Sendable {
    /// The jobs are on their way, none read yet.
    case loading
    /// They could not be read.
    case unavailable
    /// There are none.
    case none
    /// `active` of `total` are on.
    case active
  }

  public let kind: Kind
  public let active: Int
  public let total: Int
  /// Why the jobs could not be read, or read again over the list shown,
  /// when Always refused them.
  public var refusal: AlwaysRefusal?

  /// For `jobs`, the list last read (nil before one has been), or after a
  /// read `failed`: that is said until one works, also while it is asked
  /// again. A list read always says what it holds.
  init(jobs: [HermesJobDto]?, failed: Bool) {
    guard let jobs else {
      self.init(kind: failed ? .unavailable : .loading, active: 0, total: 0)
      return
    }
    if jobs.isEmpty {
      self.init(kind: .none, active: 0, total: 0)
    } else {
      self.init(kind: .active, active: jobs.filter(\.enabled).count, total: jobs.count)
    }
  }

  public init(kind: Kind, active: Int, total: Int) {
    self.kind = kind
    self.active = active
    self.total = total
  }
}

/// One row of the Hermes sessions list.
public enum HermesListRow: Equatable, Identifiable, Sendable {
  /// A Bot Mode bot, which opens its Bot Chat.
  case bot(HermesBotLine)
  /// A Group Chat, which opens its room.
  case room(HermesRoomLine)
  /// Scheduled Agents, which opens the jobs sheet.
  case scheduledAgents(HermesSchedulesSummary)
  /// A section's header with its count; `open` nil for one that does not
  /// open and close, `count` nil for none, and a "+" when it `adds`.
  case header(HermesListSection.Kind, count: Int?, open: Bool?, adds: Bool = false)
  case session(HermesSessionLine)
  /// How many scheduled runs the list leaves out, with Show.
  case hiddenRuns(count: Int)
  /// The archived sessions could not be read, with Retry.
  case archivedFailed
  /// The bots, or the rooms, could not be read, with Retry.
  case botsFailed
  case roomsFailed
  /// The sessions could not be read, with Retry, above those listed before,
  /// or where they would be when a section above has something to show. Its
  /// refusal is part of the row, so failing again for another reason draws
  /// it again.
  case sessionsFailed(refusal: AlwaysRefusal? = nil)
  /// No session to list.
  case empty
  /// A search matched titles only, and why.
  case titlesOnly(HermesSearchTitlesOnly)
  /// What a search has to say instead of hits: on its way, none, failed
  /// (with its refusal, as `sessionsFailed`).
  case searchStatus(HermesSessionsModel.SearchState, refusal: AlwaysRefusal? = nil)

  public var id: String {
    switch self {
    case .bot(let line): "bot:\(line.bot.name)"
    case .room(let line): "room:\(line.room.id)"
    case .scheduledAgents: "scheduledAgents"
    case .header(let kind, _, _, _): "header:\(kind.rawValue)"
    case .session(let line) where line.inSearch: "hit:\(line.session.id)"
    case .session(let line): "session:\(line.session.id)"
    case .hiddenRuns: "hiddenRuns"
    case .archivedFailed: "archivedFailed"
    case .botsFailed: "botsFailed"
    case .roomsFailed: "roomsFailed"
    case .sessionsFailed: "sessionsFailed"
    case .empty: "empty"
    case .titlesOnly: "titlesOnly"
    case .searchStatus: "search:status"
    }
  }
}

/// A section of the Hermes sessions list, in the Flutter sidebar's order.
public struct HermesListSection: Equatable, Identifiable, Sendable {
  public enum Kind: String, Hashable, Sendable {
    case bots, rooms, scheduledAgents, failed, pinned, conversations, hiddenRuns, archived, empty, search
  }

  public let kind: Kind
  public let rows: [HermesListRow]

  public var id: Kind { kind }
}

/// The rooms calls of one host session, in the order they were asked. The
/// host follows the rooms per session, and each opening of the drawer makes
/// its own model on that one session, so the order and who follows are
/// kept here, not in a model: a list waits for a closed drawer's unlist,
/// and a drawer that goes after a later one has listed stops nothing.
@MainActor
final class HermesRoomsCalls {
  private static let bySession = NSMapTable<AnyObject, HermesRoomsCalls>.weakToStrongObjects()

  static func of(_ client: ScreenHostClient) -> HermesRoomsCalls {
    if let calls = bySession.object(forKey: client) { return calls }
    let calls = HermesRoomsCalls()
    bySession.setObject(calls, forKey: client)
    return calls
  }

  /// The last list or unlist sent: the next goes out after it has answered.
  var last: Task<Void, Never>?
  /// The model that listed last, for which the host follows.
  var follower: ObjectIdentifier?
}

/// The sidebar's Hermes history as the native drawer shows it, as the
/// Flutter sidebar's Hermes tab does (`hermes_sessions_tab.dart`): Bots,
/// Rooms, Scheduled Agents, Pinned, Conversations, the scheduled runs left
/// out, and Archived, closed until opened, from `hermes.sessions`, listed
/// again on `hermes.changed`. It is read once the history first shows
/// (`activate`), so a drawer that shows only chats asks the gateway nothing.
/// Hermes lists one page, as the Flutter tab does: nothing pages in. The
/// rooms are followed only while the history is on screen (`onScreen`).
///
/// Only the newest answer is shown, and changes that arrive together cost
/// one list, as in `ChatListModel`. Picking a session hands it to Flutter
/// (`handOff`).
@MainActor
public final class HermesSessionsModel: ObservableObject, HermesRowActing {
  /// Where a search stands: none typed, the first answer on its way, hits
  /// shown, none found, or the search failed.
  public enum SearchState: Equatable, Sendable { case idle, searching, results, empty, failed }

  public enum Content: Equatable, Sendable {
    case loading
    case failed(ErrorCode)
    /// The host would not open a session: Retry reconnects when `canRetry`.
    case unreachable(canRetry: Bool)
    case rows
  }

  @Published public private(set) var sections: [HermesListSection] = []
  @Published public private(set) var loaded = false
  @Published public private(set) var connection: HostConnectionState
  @Published public private(set) var loadError: ErrorCode?
  /// Set with `loadError` when the list was refused by Always.
  @Published public private(set) var loadRefusal: AlwaysRefusal?
  @Published public private(set) var searchState = SearchState.idle {
    didSet { if searchState != .failed { searchRefusal = nil } }
  }
  /// Why a `.failed` search failed, when Always refused it.
  @Published public private(set) var searchRefusal: AlwaysRefusal?
  /// The last action that did not happen; the screen clears it once said.
  @Published public var failure: HermesActionFailure?
  /// What the last action has to say; the screen clears it once said.
  @Published public var notice: HermesActionNotice?
  /// The rows, by id, whose content differs from the last publish.
  public private(set) var changedRows: Set<String> = []

  /// The chat Flutter shows under the drawer, as `chats.list` and
  /// `HermesSessionDto.chatId` name it.
  public var shownChatId: String? {
    didSet { if shownChatId != oldValue { republish() } }
  }

  /// The Hermes room Flutter shows under the drawer.
  public var shownRoomId: String? {
    didSet { if shownRoomId != oldValue { republish() } }
  }

  /// Whether the history is on screen: the drawer up, this history showing
  /// and the app in front. The host follows the rooms (`hermes.rooms.list`)
  /// only meanwhile, and is told when it no longer is
  /// (`hermes.rooms.unlist`): the phone's one host session outlives the
  /// drawer. The table is `hermes-r/rooms-states.md` in the stage's notes.
  public var onScreen = false {
    didSet {
      guard onScreen != oldValue else { return }
      if onScreen {
        activate()
        if jobsFailed { readSchedules() }
        readFailedAgain()
        readRooms()
      } else {
        unfollowRooms()
      }
    }
  }

  /// Asks Flutter to do what a tap asks for, and says how it went.
  public var handOff: ((DrawerHandOff) async -> DrawerHandOffOutcome)?

  /// How long typing must pause before Hermes is asked, as the Flutter
  /// sidebar's Hermes tab waits.
  static let searchDelay = Duration.milliseconds(300)
  /// How long until schedules that could not be read are asked for again, as
  /// Flutter's list is (`kHermesFailedListWait`).
  static let failedSchedulesWait = Duration.seconds(15)
  /// The most hits asked for (`kHermesSessionSearchLimit`).
  static let searchLimit = 50

  private let client: ScreenHostClient?
  private let wait: @MainActor (Duration) async -> Void
  private var watching: AnyObject?
  /// Shown at least once: from then on it follows the host.
  private var active = false

  private var list: HermesSessions?
  private var archivedOpen = false
  private var rowsByID: [String: HermesListRow] = [:]
  /// The row picked here that Flutter is opening, and the count of picks:
  /// only the last pick's answer stops its spinner.
  private var opening: Opening?
  private var opens = 0

  private enum Opening: Equatable {
    case session(String)
    case bot(String)
  }
  /// Sessions an archive, hide or delete from here takes off, kept off
  /// until it has answered: put back if it failed.
  private var departing: Set<String> = []

  private var query = ""
  private var results = HermesSessionSearchResults()
  private var searches = 0
  private var searching: Task<Void, Never>?

  private var sent = 0
  private var shownAnswer = 0
  private var listing: Task<Void, Never>?
  private var listAgain = false

  /// Scheduled Agents: what `hermes.status` last said (nil: none read yet),
  /// and the jobs last read.
  private var status: HermesStatus?
  private var jobs: [HermesJobDto]?
  private var jobsFailed = false
  private var jobsRefusal: AlwaysRefusal?
  /// Bumped as another connection comes into use: a schedules, roster or
  /// picture read sent before is the last connection's.
  private var readsOf = 0
  /// A switch of connection is on its way (`connectionSwitching`).
  private var switching = false
  private var scheduling: Task<Void, Never>?
  private var readJobsAgain = false
  private var askStatusAgain = false
  private var schedulesAgain: Task<Void, Never>?

  /// Bots: the roster last read for the connection in use (nil: none yet),
  /// whether the section is open (`AppPreferences.hermesShowBots`, which
  /// Flutter's sidebar shares) and the taps on it here, and the pictures
  /// read, each asked once and kept for the drawer's life.
  private var roster: HermesBots?
  /// The last read of the bots failed.
  private var rosterFailed = false
  private var botsOpen = true
  private var botsTaps = 0
  /// The section's state was read for this host session: read with the
  /// first roster, and on `settings.changed`.
  private var preferencesRead = false
  private var pictures: [String: CGImage] = [:]
  private var picturesAsked: Set<String> = []
  private var rostering: Task<Void, Never>?
  private var readRosterAgain = false
  private var picturing: Task<Void, Never>?
  private var preferencing: Task<Void, Never>?

  /// Rooms: the list last read or announced for the connection in use (nil:
  /// none yet), whether the section is open (`AppPreferences.hermesShowRooms`)
  /// and the taps on it here, and whether this host session follows the list.
  private var rooms: HermesRooms?
  /// The last read of the rooms failed.
  private var roomsFailed = false
  private var roomsOpen = true
  private var roomsTaps = 0
  private var followingRooms = false
  private var rooming: Task<Void, Never>?
  private var readRoomsAgain = false
  /// The rooms calls of this model's host session, shared with every other
  /// model on it: each opening of the drawer makes its own model.
  private var roomsCalls: HermesRoomsCalls? { client.map(HermesRoomsCalls.of) }

  public init(
    client: ScreenHostClient?,
    shownChatId: String? = nil,
    wait: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
  ) {
    self.client = client
    self.shownChatId = shownChatId
    self.wait = wait
    connection = client?.state ?? .idle
    watching = client?.watch { [weak self] event in self?.take(event) }
  }

  public var content: Content {
    // A search shows its own rows and states, also over a list that failed.
    if loaded || searchState != .idle { return .rows }
    guard client != nil else { return .unreachable(canRetry: false) }
    switch connection {
    case .disconnected(.refused), .disconnected(.handshakeFailed):
      return .unreachable(canRetry: true)
    case .incompatible:
      return .unreachable(canRetry: false)
    default:
      break
    }
    // Said in the list, under sections that have something to show.
    if let loadError { return sections.isEmpty ? .failed(loadError) : .rows }
    return .loading
  }

  /// A row by its id, as last published.
  public func row(_ id: String) -> HermesListRow? { rowsByID[id] }

  /// The history shows: the list is read the first time.
  public func activate() {
    guard !active else { return }
    active = true
    if connection == .connected {
      relist()
      readSchedules(askingStatus: true)
      readRoster()
    }
  }

  private func take(_ event: HostConnectionEvent) {
    guard let client else { return }
    if connection != client.state { connection = client.state }
    guard active else { return }
    switch event {
    case .connected:
      relist()
      searchAgainSoon()
      readSchedules(askingStatus: true)
      preferencesRead = false
      readRoster()
      // A new host session, which follows nothing yet.
      followingRooms = false
      readRooms()
    case .event(_, .success(.hermesChanged(let changed))):
      relist()
      searchAgainSoon()
      // Whether jobs are offered, and the bots, are the connection's: asked
      // again for another one only. The roster has no change event, and is
      // not polled: a pull reads it.
      if changed.connection != status?.connection { readSchedules(askingStatus: true) }
      if changed.connection != roster?.connection { readRoster() }
      if changed.connection != rooms?.connection { readRooms() }
    case .event(_, .success(.hermesRoomsListChanged(let list))):
      // One sent before the host took an unlist, or during a switch, is
      // not shown.
      guard onScreen, followingRooms, !switching else { return }
      showRooms(list)
    case .event(_, .success(.settingsChanged)):
      let reading = preferencing
      preferencing = Task {
        await reading?.value
        await loadPreferences()
      }
    default:
      break
    }
  }

  /// Asks for a session again where the host would not open one; says
  /// whether it did, as nothing can be read then.
  private func reconnected() -> Bool {
    switch connection {
    case .disconnected(.refused), .disconnected(.handshakeFailed):
      client?.reconnect()
      return true
    default:
      return false
    }
  }

  /// Retry: a session again where the host refused one, else the list. Here
  /// and below, a read on its way is waited for, not followed by another.
  public func retry() {
    guard !reconnected() else { return }
    retryArchived()
    // The sessions' failure spoke for these too.
    if rosterFailed { retryBots() }
    if roomsFailed { retryRooms() }
  }

  /// The archived sessions' Retry: Hermes reads both lists again.
  public func retryArchived() { if !reconnected(), listing == nil { relist() } }

  /// The bots' Retry.
  public func retryBots() { if !reconnected(), rostering == nil { readRoster() } }

  /// The rooms' Retry.
  public func retryRooms() { if !reconnected(), rooming == nil { readRooms() } }

  // MARK: Listing

  /// Lists once the changes that arrive now have all arrived, or once more
  /// after the list on its way.
  private func relist() {
    guard client != nil, !switching else { return }
    listAgain = true
    guard listing == nil else { return }
    listing = Task {
      // One queued before a switch of connection waits for its end, which
      // lists anew.
      while listAgain, !switching {
        listAgain = false
        await listOnce()
      }
      listing = nil
    }
  }

  /// Waits until no read is on its way: the list, the jobs, the bots, the
  /// rooms, their pictures, and what any of them has read again.
  public func settled() async {
    repeat {
      while let listing { await listing.value }
      while let scheduling { await scheduling.value }
      while let preferencing {
        await preferencing.value
        if self.preferencing == preferencing { self.preferencing = nil }
      }
      while let rostering { await rostering.value }
      while let rooming { await rooming.value }
      await roomsCalls?.last?.value
      while let picturing { await picturing.value }
    } while listing != nil || scheduling != nil || rostering != nil || rooming != nil
  }

  /// Reads the jobs once the ones on their way are in, and first whether
  /// the server offers them, as Flutter's tab learns it from its
  /// capabilities (`hermesJobsOffered`): asked again `askingStatus`, or
  /// when it could not be read.
  private func readSchedules(askingStatus: Bool = false) {
    guard client != nil, !switching else { return }
    if askingStatus { askStatusAgain = true }
    readJobsAgain = true
    guard scheduling == nil else { return }
    scheduling = Task {
      while readJobsAgain, !switching {
        readJobsAgain = false
        let asking = askStatusAgain || status == nil
        askStatusAgain = false
        await readSchedulesOnce(askingStatus: asking)
      }
      scheduling = nil
    }
  }

  /// Unless the server says it has none: hidden only then.
  private var jobsOffered: Bool { hermesJobsOffered(status?.capabilities.jobs) }

  private func readSchedulesOnce(askingStatus: Bool) async {
    guard let client else { return }
    let asked = readsOf
    // One that cannot be read keeps what the last one said.
    if askingStatus {
      let read = try? await client.call(Methods.HermesStatus.self)
      guard asked == readsOf else { return }
      if let read {
        // Another connection's jobs are not this one's.
        if read.connection != status?.connection {
          jobs = nil
          jobsFailed = false
          jobsRefusal = nil
        }
        status = read
      }
    }
    guard jobsOffered else {
      republish()
      return
    }
    republish()
    do {
      let answer = try await client.call(Methods.HermesJobs.self)
      guard asked == readsOf else { return }
      // Failed, it still holds the rows last read, where there are any.
      if !answer.listFailed || !answer.jobs.isEmpty { jobs = answer.jobs }
      if jobsFailed, !answer.listFailed { readFailedAgain() }
      jobsFailed = answer.listFailed
      jobsRefusal = nil
    } catch {
      guard asked == readsOf else { return }
      jobsFailed = true
      jobsRefusal = AlwaysRefusal(error)
    }
    republish()
    if jobsFailed { readSchedulesAgainSoon() }
  }

  /// Schedules that could not be read are asked for again while the history
  /// is on screen, or as it is next; nothing else would tell of their return.
  private func readSchedulesAgainSoon() {
    guard schedulesAgain == nil else { return }
    schedulesAgain = Task { [weak self, wait] in
      await wait(Self.failedSchedulesWait)
      guard let self else { return }
      schedulesAgain = nil
      if jobsFailed, onScreen { readSchedules() }
    }
  }

  /// Reads the sessions, or their archived ones, the bots and the rooms again
  /// where they could not be read, while the history is on screen: as it comes
  /// there, and once the schedules, which ask on a timer, can be read again.
  /// Nothing else tells that Hermes is back. One whose read is on its way is
  /// left alone, so none is sent after the history has gone.
  private func readFailedAgain() {
    guard onScreen else { return }
    if loadError != nil || list?.archivedFailed == true, listing == nil { relist() }
    if rosterFailed, rostering == nil { readRoster() }
    if roomsFailed, rooming == nil { readRooms() }
  }

  // MARK: Bots

  /// Reads the bots once the read on its way is in, the first time with the
  /// section's state before them: a roster shown before it would open a
  /// section that then closes.
  private func readRoster() {
    guard client != nil, !switching else { return }
    readRosterAgain = true
    guard rostering == nil else { return }
    rostering = Task {
      while readRosterAgain, !switching {
        readRosterAgain = false
        await readRosterOnce()
      }
      rostering = nil
    }
  }

  private func readRosterOnce() async {
    guard client != nil else { return }
    let asked = readsOf
    await preferencesFirst()
    guard let client else { return }
    guard asked == readsOf else { return }
    let read = try? await client.call(Methods.HermesBotsList.self)
    guard asked == readsOf else { return }
    // A read that fails keeps the bots shown, and says so.
    rosterFailed = read == nil
    guard let answer = read else {
      republish()
      return
    }
    if answer.connection != roster?.connection {
      pictures.removeAll()
      picturesAsked.removeAll()
    }
    // A bot that no longer has a picture draws its shape; one given one
    // again is asked again.
    let withPictures = Set(answer.bots.filter(\.hasAvatar).map(\.name))
    pictures = pictures.filter { withPictures.contains($0.key) }
    picturesAsked.formIntersection(withPictures)
    roster = answer
    republish()
    readPictures()
  }

  /// The sections' state, read for this host session before the first
  /// roster or rooms: a section shown before it would open and then close.
  private func preferencesFirst() async {
    if !preferencesRead {
      preferencesRead = true
      let reading = preferencing
      preferencing = Task {
        await reading?.value
        await loadPreferences()
      }
    }
    await preferencing?.value
  }

  /// Whether Bots and Rooms are open, as the app's preferences say, unless
  /// each was tapped here since the read began.
  private func loadPreferences() async {
    guard let client else { return }
    let (bots, rooms) = (botsTaps, roomsTaps)
    guard let app = try? await client.call(Methods.SettingsGetApp.self) else { return }
    var changed = false
    if bots == botsTaps, app.hermesShowBots != botsOpen {
      botsOpen = app.hermesShowBots
      changed = true
    }
    if rooms == roomsTaps, app.hermesShowRooms != roomsOpen {
      roomsOpen = app.hermesShowRooms
      changed = true
    }
    guard changed else { return }
    republish()
    readPictures()
  }

  /// Opens or closes Bots, and keeps that in the app's preferences, which
  /// the Flutter sidebar shares.
  public func toggleBots() {
    botsOpen.toggle()
    botsTaps += 1
    republish()
    readPictures()
    guard let client else { return }
    let patch = AppPreferencesPatch(hermesShowBots: botsOpen)
    Task { _ = try? await client.call(Methods.SettingsSetApp.self, patch) }
  }

  /// Bot `name`'s picture, once read; nil while its face is its shape.
  public func picture(_ name: String) -> CGImage? { pictures[name] }

  /// Reads, one at a time, the pictures of the bots shown, in Bots or on a
  /// room's faces, that have one and were not asked yet. One that cannot be
  /// read, or is not a picture, leaves the shape.
  private func readPictures() {
    guard client != nil, !switching, picturing == nil, nextPicture() != nil else { return }
    picturing = Task {
      while let name = nextPicture() { await readPicture(name) }
      picturing = nil
    }
  }

  private func nextPicture() -> String? {
    guard !switching, let roster else { return nil }
    var shown = botsOpen ? roster.bots.map(\.name) : []
    if roomsOpen {
      shown += (rooms?.rooms ?? []).flatMap { $0.members.prefix(3).map(\.profile) }
    }
    let withPictures = Set(roster.bots.filter(\.hasAvatar).map(\.name))
    return shown.first { withPictures.contains($0) && !picturesAsked.contains($0) }
  }

  private func readPicture(_ name: String) async {
    guard let client else { return }
    picturesAsked.insert(name)
    let asked = readsOf
    let answer = try? await client.call(
      Methods.HermesBotsAvatar.self, HermesBotRef(name: name, connection: roster?.connection))
    guard asked == readsOf, let image = answer?.image else { return }
    let picture = await Task.detached(priority: .utility) { hermesBotPicture(image) }.value
    // The roster may have been read again meanwhile, without this picture.
    guard asked == readsOf, let picture,
      roster?.bots.contains(where: { $0.name == name && $0.hasAvatar }) == true
    else { return }
    pictures[name] = picture
    republish()
  }

  /// Bot `name`'s Bot Chat, opened by Flutter as its row in the Hermes tab
  /// opens it; its row spins until Flutter says how it went.
  @discardableResult
  public func openBot(_ name: String) async -> DrawerHandOffOutcome {
    opens += 1
    let pick = opens
    opening = .bot(name)
    republish()
    let outcome = await perform(.openHermesBot(name))
    guard opens == pick else { return outcome }
    opening = nil
    republish()
    return outcome
  }

  // MARK: Rooms

  /// Reads the rooms once the read on its way is in, while the history is
  /// on screen: the host follows them from the first read on.
  private func readRooms() {
    guard client != nil, onScreen, !switching, connection == .connected else { return }
    readRoomsAgain = true
    guard rooming == nil else { return }
    rooming = Task {
      while readRoomsAgain, onScreen, !switching {
        readRoomsAgain = false
        await readRoomsOnce()
      }
      rooming = nil
    }
  }

  private func readRoomsOnce() async {
    let asked = readsOf
    await preferencesFirst()
    guard let client, let calls = roomsCalls else { return }
    // An unlist on its way first, this model's or an earlier drawer's.
    await calls.last?.value
    guard asked == readsOf, onScreen else { return }
    followingRooms = true
    calls.follower = ObjectIdentifier(self)
    let before = calls.last
    let call = Task {
      await before?.value
      return try? await client.call(Methods.HermesRoomsList.self)
    }
    calls.last = Task { _ = await call.value }
    let answer = await call.value
    guard asked == readsOf else { return }
    guard let answer else {
      roomsFailed = true
      republish()
      return
    }
    showRooms(answer)
  }

  /// Shows `list`, unless it could not be read and the rooms shown are the
  /// same connection's: those stay, as a failed roster read keeps the bots.
  private func showRooms(_ list: HermesRooms) {
    let kept = list.failed && rooms != nil && rooms?.connection == list.connection
    roomsFailed = list.failed
    if !kept { rooms = list }
    republish()
    readPictures()
  }

  /// The host no longer follows the rooms for this session; a read not yet
  /// sent is not sent.
  private func unfollowRooms() {
    readRoomsAgain = false
    guard followingRooms, let client, let calls = roomsCalls else { return }
    followingRooms = false
    // A later drawer has listed since: the host follows for that one.
    guard calls.follower == ObjectIdentifier(self) else { return }
    calls.follower = nil
    let before = calls.last
    calls.last = Task {
      await before?.value
      _ = try? await client.call(Methods.HermesRoomsUnlist.self)
    }
  }

  /// Opens or closes Rooms, and keeps that in the app's preferences, which
  /// the Flutter sidebar shares.
  public func toggleRooms() {
    roomsOpen.toggle()
    roomsTaps += 1
    republish()
    readPictures()
    guard let client else { return }
    let patch = AppPreferencesPatch(hermesShowRooms: roomsOpen)
    Task { _ = try? await client.call(Methods.SettingsSetApp.self, patch) }
  }

  /// Room `id`, opened by Flutter as its row in the Hermes tab opens it.
  @discardableResult
  public func openRoom(_ id: String) async -> DrawerHandOffOutcome {
    await perform(.openHermesRoom(id))
  }

  /// The sheet that makes a room, which Flutter shows once the drawer has
  /// gone.
  public func newRoom() async { _ = await perform(.newHermesRoom) }

  // MARK: Connections

  /// A switch to another Hermes connection is on its way. The host acts by
  /// session id on whichever connection it has in use, so the rows showing,
  /// the last connection's, go now, and nothing is read until
  /// `connectionChanged` says the switch has ended.
  public func connectionSwitching() {
    guard active else { return }
    switching = true
    forgetConnection()
    publish()
  }

  /// Another Hermes connection is in use, or a switch ended without one:
  /// what was listed and found for the last one is not this one's, so the
  /// list loads anew, as the Flutter tab's does, a search showing is asked
  /// again, and so are the schedules. An answer to a read sent before is
  /// not shown.
  public func connectionChanged() {
    guard active else { return }
    switching = false
    forgetConnection()
    publish()
    relist()
    searchAgainSoon()
    readSchedules(askingStatus: true)
    readRoster()
    readRooms()
  }

  private func forgetConnection() {
    shownAnswer = sent
    list = nil
    loaded = false
    loadError = nil
    loadRefusal = nil
    results = HermesSessionSearchResults()
    searches += 1
    searching?.cancel()
    if searchState != .idle { searchState = .searching }
    readsOf += 1
    status = nil
    jobs = nil
    jobsFailed = false
    jobsRefusal = nil
    roster = nil
    rosterFailed = false
    rooms = nil
    roomsFailed = false
    pictures.removeAll()
    picturesAsked.removeAll()
    // The rows go, and an open picked from them with its spinner.
    opening = nil
    opens += 1
  }

  private func listOnce() async {
    guard let client else { return }
    sent += 1
    let request = sent
    do {
      let answer = try await client.call(Methods.HermesSessions.self)
      show(answer, answering: request)
    } catch {
      guard request > shownAnswer else { return }
      loadError = (error as? RpcError)?.code ?? .internal
      loadRefusal = AlwaysRefusal(error)
      // Said in the list when a section above has something to show.
      republish()
    }
  }

  /// Pull to refresh: Hermes reads its lists again (`hermes.sessions` does
  /// each time), then, with a query, the search; a failed read keeps the
  /// rows and says so.
  public func refresh() async {
    guard !reconnected() else { return }
    // The lists first, also during a search: a title match reads them.
    relist()
    readSchedules()
    readRoster()
    readRooms()
    await settled()
    // The list says it above its rows. A search's hits have no place for it:
    // say it over them, as the Archived panel does.
    if searchState != .idle, content == .rows, loadError != nil {
      failure = loadRefusal.map { .refused($0) } ?? .refresh
    }
    if !query.isEmpty { await searchNow() }
  }

  /// Opens or closes Archived, here only, as the Flutter sidebar does.
  public func toggleArchived() {
    archivedOpen.toggle()
    republish()
  }

  /// Lists the scheduled runs again (Show Scheduled Runs, in the app's
  /// settings, which the Flutter sidebar shares).
  public func showScheduledRuns() async {
    guard let client else { return }
    _ = try? await client.call(
      Methods.SettingsSet.self, AppSettingsPatch(hermesShowScheduledSessions: true))
    relist()
    await settled()
  }

  // MARK: Hand-offs

  /// Hands session `id` to Flutter to open; its row spins until Flutter
  /// says how it went.
  public func open(_ id: String) async {
    opens += 1
    let pick = opens
    opening = .session(id)
    republish()
    _ = await perform(.openHermesSession(id))
    guard opens == pick else { return }
    opening = nil
    republish()
  }

  public func newChat() async { _ = await perform(.newHermesChat) }

  /// The Scheduled Agents sheet, which Flutter shows once the drawer has
  /// gone.
  public func openScheduledAgents() async { _ = await perform(.openScheduledAgents) }

  private func perform(_ request: DrawerHandOff) async -> DrawerHandOffOutcome {
    await handOff?(request) ?? .failed
  }

  // MARK: Search

  /// Searches for `text` once typing pauses (`searchDelay`): Hermes's own
  /// search, falling back to the listed titles where it cannot search, as
  /// the Flutter sidebar's Hermes tab does. An empty query brings the list
  /// back.
  public func search(_ text: String) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed != query else { return }
    query = trimmed
    searches += 1
    searching?.cancel()
    guard !trimmed.isEmpty else {
      results = HermesSessionSearchResults()
      if searchState != .idle { searchState = .idle }
      republish()
      // The lists are on screen again.
      readFailedAgain()
      return
    }
    if searchState == .idle {
      searchState = .searching
      republish()
    }
    askSoon()
  }

  private func askSoon() {
    let asked = searches
    let wait = wait
    searching = Task { [weak self] in
      await wait(Self.searchDelay)
      guard let self, asked == self.searches else { return }
      await self.ask(asked)
    }
  }

  /// Asked again once the changes that arrive now have paused: Hermes's
  /// list changed, which its search may show.
  private func searchAgainSoon() {
    guard !query.isEmpty else { return }
    searches += 1
    searching?.cancel()
    askSoon()
  }

  private func searchNow() async {
    searches += 1
    await ask(searches)
  }

  private func ask(_ asked: Int) async {
    // Asked again once a switch of connection has ended.
    guard let client, !switching else { return }
    let next: SearchState
    do {
      let answer = try await client.call(
        Methods.HermesSessionsSearch.self,
        HermesSessionSearch(query: query, limit: Self.searchLimit, matchTitles: true))
      guard asked == searches else { return }
      results = answer
      next = answer.hits.isEmpty ? .empty : .results
    } catch {
      guard asked == searches else { return }
      results = HermesSessionSearchResults()
      next = .failed
      searchRefusal = AlwaysRefusal(error)
    }
    if searchState != next { searchState = next }
    republish()
  }

  // MARK: Actions

  public func setPinned(_ session: HermesSessionRef, _ pinned: Bool) async {
    await change(session.id, failing: .update) {
      try await $0.call(Methods.HermesSessionsUpdate.self, session.update(pinned: pinned))
    }
  }

  public func setArchived(_ session: HermesSessionRef, _ archived: Bool) async {
    await change(session.id, failing: .update, leaves: archived) {
      try await $0.call(Methods.HermesSessionsUpdate.self, session.update(archived: archived))
    }
  }

  /// Out of every list; Hermes settings' Hidden Chats has it.
  public func hide(_ session: HermesSessionRef) async {
    let hidden = await change(session.id, failing: .update, leaves: true, offHits: true) {
      try await $0.call(Methods.HermesSessionsUpdate.self, session.update(hidden: true))
    }
    if hidden { notice = .hidden }
  }

  public func rename(_ session: HermesSessionRef, to title: String) async {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    await change(session.id, failing: .rename) {
      try await $0.call(Methods.HermesRenameSession.self, session.rename(trimmed))
    }
  }

  /// Asked once the person has confirmed it.
  public func delete(_ session: HermesSessionRef) async {
    await change(session.id, failing: .delete, leaves: true, offHits: true) {
      try await $0.call(Methods.HermesDeleteSession.self, session)
    }
  }

  /// A copy to go on from, listed as Hermes lists it; it does not open, as
  /// in the Flutter sidebar.
  public func fork(_ session: HermesSessionRef) async {
    guard let client else { return }
    do {
      _ = try await client.call(Methods.HermesForkSession.self, session)
    } catch {
      failure = .failed(.fork, error)
      return
    }
    relist()
    if !query.isEmpty { await searchNow() }
  }

  /// Runs an action on session `id` and shows the lists it answers with. A
  /// session that `leaves` is off at once, and back if refused. A search
  /// showing is asked again; a session gone from every list (`offHits`) is
  /// off the hits too, as a change may overtake that search. Says whether
  /// it happened.
  @discardableResult
  private func change(
    _ id: String,
    failing: HermesActionFailure,
    leaves: Bool = false,
    offHits: Bool = false,
    _ call: (ScreenHostClient) async throws -> HermesSessions
  ) async -> Bool {
    guard let client else { return false }
    if leaves {
      departing.insert(id)
      republish()
    }
    sent += 1
    let request = sent
    let answer: HermesSessions
    do {
      answer = try await call(client)
    } catch {
      if leaves {
        departing.remove(id)
        republish()
      }
      failure = .failed(failing, error)
      return false
    }
    if !show(answer, answering: request) { republish() }
    if !query.isEmpty { await searchNow() }
    if offHits {
      results.hits.removeAll { $0.sessionId == id }
      if searchState == .results, results.hits.isEmpty { searchState = .empty }
    }
    if leaves {
      departing.remove(id)
      republish()
    }
    return true
  }

  // MARK: Publishing

  /// Shows `answer` unless a newer one is shown; says whether it did.
  @discardableResult
  private func show(_ answer: HermesSessions, answering request: Int) -> Bool {
    guard request > shownAnswer else { return false }
    shownAnswer = request
    // An action's lists end the failure of a read too.
    if loadError != nil {
      loadError = nil
      loadRefusal = nil
    }
    list = answer
    publish()
    return true
  }

  private func republish() {
    guard list != nil || searchState != .idle || loadError != nil else { return }
    publish()
  }

  /// Sets only what changed: a list that repeats the rows publishes nothing.
  private func publish() {
    let next = searchState == .idle ? listRows() : searchRows()
    var byID: [String: HermesListRow] = [:]
    var changed: Set<String> = []
    for section in next {
      for row in section.rows {
        byID[row.id] = row
        if let old = rowsByID[row.id], old != row { changed.insert(row.id) }
      }
    }
    if sections != next {
      changedRows = changed
      rowsByID = byID
      sections = next
    }
    if list != nil, !loaded { loaded = true }
  }

  private func line(_ session: HermesSessionDto, inSearch: Bool = false) -> HermesListRow {
    var line = HermesSessionLine(
      session: session, selected: session.chatId == shownChatId,
      opening: opening == .session(session.id))
    line.inSearch = inSearch
    return .session(line)
  }

  /// The sections, as `_sessionSlivers` in hermes_sessions_tab.dart builds
  /// them.
  private func listRows() -> [HermesListSection] {
    guard list != nil || loadError != nil else { return [] }
    var sections = botRows() + roomRows()
    // Above the sessions, as Flutter's tab has it under Bots and Rooms.
    if jobsOffered {
      var summary = HermesSchedulesSummary(jobs: jobs, failed: jobsFailed)
      if summary.kind != .loading { summary.refusal = jobsRefusal }
      sections.append(HermesListSection(kind: .scheduledAgents, rows: [.scheduledAgents(summary)]))
    }
    guard list == nil else { return sections + sessionRows() }
    // The sessions could not be read: where they would be, under what is
    // above, as Flutter's tab keeps its sections over its error. With
    // nothing above, the history says so on its own (`content`).
    guard !sections.isEmpty else { return [] }
    return sections + [HermesListSection(kind: .conversations, rows: [.sessionsFailed(refusal: loadRefusal)])]
  }

  /// Rooms, after Bots, while the gateway has some or one can be made, or
  /// while they could not be read, as `HermesRoomsSection` shows them. The
  /// sessions' failure speaks for theirs.
  private func roomRows() -> [HermesListSection] {
    let failed = roomsFailed && loadError == nil
    var seen: Set<String> = []
    let shown = rooms?.available == true ? rooms : nil
    let listed = (shown?.rooms ?? []).filter { seen.insert($0.id).inserted }
    let adds = shown?.canCreate == true
    guard !listed.isEmpty || adds || failed else { return [] }
    var rows: [HermesListRow] = [
      .header(.rooms, count: listed.isEmpty ? nil : listed.count, open: roomsOpen, adds: adds)
    ]
    if failed { rows.append(.roomsFailed) }
    if roomsOpen {
      rows += listed.map {
        .room(HermesRoomLine(room: $0, selected: $0.id == shownRoomId, faces: faces(of: $0)))
      }
    }
    return [HermesListSection(kind: .rooms, rows: rows)]
  }

  /// A room's first three bots' faces, as `HermesRoomAvatarStack` draws
  /// them: a roster bot's own, else a squircle in a colour of its profile.
  private func faces(of room: HermesRoomDto) -> [HermesFace] {
    room.members.prefix(3).map { member in
      guard let bot = roster?.bots.first(where: { $0.name == member.profile }) else {
        return HermesFace(shape: .squircle, color: hermesRoomMemberFaceColor(member.profile))
      }
      return HermesFace(
        shape: hermesBotFace(bot.shape), color: hermesBotFaceColor(bot.color),
        picture: pictures[bot.name] == nil ? nil : bot.name)
    }
  }

  /// Bots, first, while the gateway has some (`_botSlivers`).
  private func botRows() -> [HermesListSection] {
    var seen: Set<String> = []
    let bots = (roster?.bots ?? []).filter { seen.insert($0.name).inserted }
    // The sessions' failure speaks for theirs.
    let failed = rosterFailed && loadError == nil
    guard !bots.isEmpty || failed else { return [] }
    var rows: [HermesListRow] = [.header(.bots, count: bots.isEmpty ? nil : bots.count, open: botsOpen)]
    if failed { rows.append(.botsFailed) }
    if botsOpen {
      rows += bots.map {
        .bot(
          HermesBotLine(
            bot: $0, selected: showsChat(of: $0), opening: opening == .bot($0.name),
            hasPicture: pictures[$0.name] != nil))
      }
    }
    return [HermesListSection(kind: .bots, rows: rows)]
  }

  /// Whether the chat Flutter shows is one of `bot`'s: any of its Bot Chat
  /// ids, as `HermesBot.ownsSession` checks.
  private func showsChat(of bot: HermesBotDto) -> Bool {
    let prefix = "local:hermes_"
    guard let shown = shownChatId, shown.hasPrefix(prefix) else { return false }
    let id = String(shown.dropFirst(prefix.count))
    return bot.sessionId == id || bot.sessionIds.contains(id)
  }

  private func sessionRows() -> [HermesListSection] {
    guard let list else { return [] }
    // A session once, as the later read (the archived one) has it: one that
    // moved between the two reads, or across a page, is listed twice, and
    // the collection view refuses a repeated row.
    var seen = departing
    let archived = list.archived.filter { seen.insert($0.id).inserted }
    let sessions = list.sessions.filter { seen.insert($0.id).inserted }
    let pinned = sessions.filter(\.pinned)
    let recent = sessions.filter { !$0.pinned }
    var sections: [HermesListSection] = []
    if loadError != nil {
      sections.append(HermesListSection(kind: .failed, rows: [.sessionsFailed(refusal: loadRefusal)]))
    } else if sessions.isEmpty, archived.isEmpty, !list.archivedFailed, list.hiddenScheduledRuns == 0 {
      return [HermesListSection(kind: .empty, rows: [.empty])]
    }
    if !pinned.isEmpty {
      sections.append(
        HermesListSection(
          kind: .pinned,
          rows: [.header(.pinned, count: pinned.count, open: nil)] + pinned.map { line($0) }))
    }
    if !recent.isEmpty {
      sections.append(
        HermesListSection(
          kind: .conversations,
          rows: [.header(.conversations, count: recent.count, open: nil)] + recent.map { line($0) }))
    }
    if list.hiddenScheduledRuns > 0 {
      sections.append(
        HermesListSection(kind: .hiddenRuns, rows: [.hiddenRuns(count: list.hiddenScheduledRuns)]))
    }
    var archivedRows: [HermesListRow] = []
    if !archived.isEmpty {
      archivedRows.append(.header(.archived, count: archived.count, open: archivedOpen))
      if archivedOpen { archivedRows += archived.map { line($0) } }
    }
    // The sessions' failure speaks for theirs: one request reads both.
    if list.archivedFailed, loadError == nil {
      if archived.isEmpty { archivedRows.append(.header(.archived, count: nil, open: nil)) }
      archivedRows.append(.archivedFailed)
    }
    if !archivedRows.isEmpty {
      sections.append(HermesListSection(kind: .archived, rows: archivedRows))
    }
    return sections
  }

  /// The search's hits, flat, each drawn as the list has the session where
  /// it holds it, else as the hit names it; a note first when only titles
  /// were matched.
  private func searchRows() -> [HermesListSection] {
    var rows: [HermesListRow] = []
    if searchState == .results || searchState == .empty, let why = results.titlesOnly {
      rows.append(.titlesOnly(why))
    }
    if searchState == .results {
      // The archived copy of a session both reads list, as the list's rows.
      let listed = (list?.archived ?? []) + (list?.sessions ?? [])
      let known = Dictionary(listed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
      var seen: Set<String> = []
      for hit in results.hits where !departing.contains(hit.sessionId) && seen.insert(hit.sessionId).inserted {
        let session =
          known[hit.sessionId]
          ?? HermesSessionDto(
            id: hit.sessionId, chatId: hit.chatId, title: hit.title,
            listTitle: hit.title.isEmpty ? nil : hit.title, updatedAtMs: hit.updatedAtMs,
            archived: hit.archived, connection: hit.connection)
        rows.append(line(session, inSearch: true))
      }
    }
    if !rows.contains(where: { if case .session = $0 { true } else { false } }) {
      rows.append(.searchStatus(searchState == .results ? .empty : searchState, refusal: searchRefusal))
    }
    return [HermesListSection(kind: .search, rows: rows)]
  }
}
