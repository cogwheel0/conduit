import 'dart:async';

import 'package:riverpod/riverpod.dart';
import 'package:uuid/uuid.dart';

import 'package:conduit_core/features/hermes/models/hermes_room.dart';
import 'package:conduit_core/features/hermes/models/hermes_room_log.dart';
import 'package:conduit_core/features/hermes/providers/hermes_list_reads.dart'
    show doNotRetryHermesListRead;
import 'package:conduit_core/features/hermes/providers/hermes_gone_drafts.dart'
    show hermesDraftOwnerProvider;
import 'package:conduit_core/features/hermes/providers/hermes_list_rows.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_room_names.dart';
import 'package:conduit_core/features/hermes/providers/hermes_room_drafts.dart';
import 'package:conduit_core/features/hermes/providers/hermes_room_sends.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/refused_drafts.dart';
import 'package:conduit_core/providers/unanswered_changes.dart';

/// The most events a room keeps on screen; older ones drop off the top.
const int kMaxHermesRoomEventsShown = 2000;

/// How often an open room reads its log again; Hermes pushes no room
/// events.
const Duration kHermesRoomPollInterval = Duration(seconds: 2);

/// What this gateway can do with Group Chats. Null on the API server and on
/// a gateway without rooms, which hides the sidebar section. A read that
/// failed for another reason is an error.
final hermesRoomCapabilitiesProvider = FutureProvider<HermesRoomCapabilities?>((
  ref,
) async {
  final service = ref.watch(hermesApiServiceProvider);
  if (service is! HermesDesktopApiService) return null;
  ref.watch(hermesDesktopContractProvider);
  try {
    final capabilities = await service.roomCapabilities();
    return hermesReadFrom<HermesRoomCapabilities>(service, capabilities);
  } on HermesDesktopRpcException catch (error) {
    // Only a gateway without the method has no rooms.
    if (error.code == -32601) return null;
    rethrow;
  }
}, retry: doNotRetryHermesListRead);

/// Whether the Hermes sidebar tab shows its Rooms section expanded.
class HermesShowRoomsNotifier extends Notifier<bool> {
  @override
  bool build() =>
      PreferencesStore.getBool(PreferenceKeys.hermesShowRooms) ?? true;

  void toggle() {
    state = !state;
    PreferencesStore.put(PreferenceKeys.hermesShowRooms, state);
  }

  /// Shows [value] at once and stores it, as [toggle] does. A store that
  /// refuses the write throws, and the section goes back to what is stored.
  Future<void> set(bool value) async {
    state = value;
    try {
      await PreferencesStore.putOrKeep(PreferenceKeys.hermesShowRooms, value);
    } catch (_) {
      if (ref.mounted) state = build();
      rethrow;
    }
  }
}

final hermesShowRoomsProvider = NotifierProvider<HermesShowRoomsNotifier, bool>(
  HermesShowRoomsNotifier.new,
);

/// The room on screen, which the sidebar marks as selected.
class HermesOpenRoomNotifier extends Notifier<String?> {
  @override
  String? build() => null;

  void set(String? roomId) => state = roomId;

  /// Forgets [roomId] unless another room opened since.
  void clear(String roomId) {
    if (ref.mounted && state == roomId) state = null;
  }
}

final hermesOpenRoomProvider =
    NotifierProvider<HermesOpenRoomNotifier, String?>(
      HermesOpenRoomNotifier.new,
    );

/// The gateway's live Group Chats, most recently active first. Empty on
/// the API server.
final hermesRoomsProvider = FutureProvider<List<HermesRoom>>((ref) async {
  final service = ref.watch(hermesApiServiceProvider);
  if (service is! HermesDesktopApiService) return const [];
  ref.watch(hermesDesktopContractProvider);
  final rooms = await readHermesRooms(ref, service);
  return hermesReadFrom(service, [
    for (final room in rooms)
      if (!room.disbanded) room,
  ]);
}, retry: doNotRetryHermesListRead);

/// The rooms disbanded here, by id: gone from the list with the press, whatever a
/// read says meanwhile.
final hermesRoomsLeavingProvider =
    NotifierProvider<HermesRoomsLeaving, Set<String>>(HermesRoomsLeaving.new);

class HermesRoomsLeaving extends Notifier<Set<String>> {
  @override
  Set<String> build() {
    ref.watch(hermesApiServiceProvider);
    return const {};
  }

  /// Ends room [roomId] of the connection in use for good. Refused, it is in the
  /// list again, and this throws.
  Future<void> disband(String roomId) async {
    final service = ref.read(hermesApiServiceProvider);
    if (service is! HermesDesktopApiService) {
      throw StateError('Group Chats need a Desktop Gateway.');
    }
    bool still() =>
        ref.mounted && identical(service, ref.read(hermesApiServiceProvider));
    state = {...state, roomId};
    try {
      await service.disbandRoom(roomId);
    } catch (_) {
      if (still()) state = {...state}..remove(roomId);
      rethrow;
    }
    if (still()) ref.invalidate(hermesRoomsProvider);
  }
}

/// An open room: what Hermes last reported, and its log so far.
class HermesRoomView {
  const HermesRoomView({
    this.snapshot,
    this.events = const [],
    this.loaded = false,
    this.readError,
    this.gone = false,
    this.unsent = const [],
    this.unsaved,
  });

  final HermesRoomState? snapshot;
  final List<HermesRoomEvent> events;

  /// Whether the room has been read once.
  final bool loaded;

  /// Why the last read failed; the last good read stays shown.
  final Object? readError;

  /// The room is no longer on the gateway (disbanded, or not this user's).
  final bool gone;

  /// The messages written here that [events] doesn't show yet.
  final List<HermesRoomUnsent> unsent;

  /// What was typed for its [context] last and refused, and why. [context] is without
  /// it again.
  final ({HermesRoomContext context, Object error})? unsaved;

  HermesRoom? get room => snapshot?.room;
  HermesRoomContext? get context => snapshot?.context;
  HermesRoomDriverStatus? get driver => snapshot?.driver;

  ({bool manage, bool discuss, bool stop}) get actions => hermesRoomActions(
    present: room != null,
    gone: gone,
    driver: driver != null,
    working: driver?.working ?? false,
    memberActive: driver?.memberActivity.isNotEmpty ?? false,
  );

  HermesRoomView copyWith({
    HermesRoomState? snapshot,
    List<HermesRoomEvent>? events,
    bool? loaded,
    Object? readError = _keep,
    bool? gone,
    List<HermesRoomUnsent>? unsent,
    ({HermesRoomContext context, Object error})? Function()? unsaved,
  }) => HermesRoomView(
    snapshot: snapshot ?? this.snapshot,
    events: events ?? this.events,
    loaded: loaded ?? this.loaded,
    readError: identical(readError, _keep) ? this.readError : readError,
    gone: gone ?? this.gone,
    unsent: unsent ?? this.unsent,
    unsaved: unsaved == null ? this.unsaved : unsaved(),
  );
}

const Object _keep = Object();

typedef _RefusedContexts =
    RefusedDrafts<String, ({HermesRoomContext context, Object error})>;

/// By room, for as long as the connection is in use: the room may have been left
/// before its save is answered, and opened again.
final _refusedContextsProvider = Provider<_RefusedContexts>((ref) {
  ref.watch(hermesApiServiceProvider);
  return RefusedDrafts(onKept: ref.notifyListeners);
});

/// Reads one room and acts in it. The room's page polls [refresh] while it
/// is on screen.
class HermesRoomController extends Notifier<HermesRoomView> {
  HermesRoomController(this.roomId);

  final String roomId;

  HermesDesktopApiService? _service;

  /// The room as it was read or saved last.
  HermesRoomState? _said;

  /// What it is for and who answers, as saved here and not answered yet.
  var _contexts = UnansweredChanges<HermesRoomContext>();

  /// What was typed of that and refused ([HermesRoomView.unsaved]).
  late _RefusedContexts _refused;
  Future<void>? _refreshing;
  int? _epoch;
  int _seq = 0;
  late HermesRoomPlace _place;
  String? _stopId;
  DateTime? _listRefreshedAt;

  @override
  HermesRoomView build() {
    final service = ref.watch(hermesApiServiceProvider);
    _service = service is HermesDesktopApiService ? service : null;
    _said = null;
    _contexts = UnansweredChanges();
    _refused = ref.read(_refusedContextsProvider);
    ref.listen(_refusedContextsProvider, (_, refused) {
      // One saved from here comes with what the room shows again.
      if (_contexts.isWaiting) return;
      state = state.copyWith(unsaved: () => refused[roomId]);
    });
    _refreshing = null;
    _epoch = null;
    _seq = 0;
    _stopId = null;
    _listRefreshedAt = null;
    final place = _place = (
      owner: ref.watch(hermesDraftOwnerProvider) ?? '',
      roomId: roomId,
    );
    ref.listen(
      hermesRoomSendsProvider.select((sends) => sends[place]),
      (_, unsent) => state = state.copyWith(unsent: unsent ?? const []),
    );
    ref.listen(hermesRoomNamesProvider, (_, _) {
      if (_said case final said?) {
        state = state.copyWith(snapshot: _named(said));
      }
    });
    unawaited(_sends.open(place));
    return HermesRoomView(
      unsent: _sends.of(place),
      unsaved: _refused[roomId],
    );
  }

  HermesRoomState _named(HermesRoomState said) => HermesRoomState(
    room: hermesRoomNamed(said.room, ref.read(hermesRoomNamesProvider)),
    context: _contexts.shown ?? said.context,
    driver: said.driver,
  );

  HermesRoomNames get _names => ref.read(hermesRoomNamesProvider.notifier);

  HermesRoomSends get _sends => ref.read(hermesRoomSendsProvider.notifier);

  HermesDesktopApiService get _api =>
      _service ?? (throw StateError('Group Chats need a Desktop Gateway.'));

  bool _current(HermesDesktopApiService service) =>
      ref.mounted && identical(_service, service);

  /// Reads what changed; overlapping calls share one read.
  Future<void> refresh() => _refreshing ??= _refresh().whenComplete(() {
    _refreshing = null;
  });

  Future<void> _refresh() async {
    final service = _service;
    if (service == null) {
      state = state.copyWith(loaded: true, gone: true);
      return;
    }
    try {
      // Theirs is a place in the log, and the log tells which of them arrived.
      await _sends.open(_place);
      if (!_current(service)) return;
      final snapshot = await _names.reading(
        () => service.roomState(roomId),
        (snapshot) => [snapshot.room],
      );
      if (!_current(service)) return;
      final room = snapshot.room;
      final latest = room.latestSeq;
      // A new authority epoch, or a log shorter than what was read, starts
      // the log again.
      final fresh =
          !state.loaded ||
          room.authorityEpoch != _epoch ||
          (latest != null && latest < _seq);
      final since = fresh ? 0 : _seq;
      final events = await service.roomEventsSince(
        roomId,
        sinceSeq: since,
        latestSeq: latest,
      );
      if (!_current(service)) return;
      var merged = fresh
          ? events
          : events.isEmpty
          ? state.events
          : [...state.events, ...events.where((event) => event.seq > since)];
      if (merged.length > kMaxHermesRoomEventsShown) {
        merged = merged.sublist(merged.length - kMaxHermesRoomEventsShown);
      }
      _epoch = room.authorityEpoch;
      _seq = merged.isEmpty ? since : merged.last.seq;
      _sends.logged(_place, merged);
      _said = snapshot;
      if (snapshot.context case final context?) _contexts.read(context);
      state = state.copyWith(
        snapshot: _named(snapshot),
        // An unchanged log keeps its identity, so nothing re-projects it.
        events: identical(merged, state.events)
            ? state.events
            : List.unmodifiable(merged),
        loaded: true,
        readError: null,
        gone: room.disbanded,
      );
      _refreshListIfStale(room);
    } catch (error) {
      if (!_current(service)) return;
      final gone = await _roomGone(service);
      if (!_current(service)) return;
      state = state.copyWith(loaded: true, readError: error, gone: gone);
    }
  }

  /// Reads the sidebar's room list again, at most every 30 seconds, when
  /// it shows this room under an older name or last activity.
  void _refreshListIfStale(HermesRoom room) {
    final listed = ref
        .read(hermesRoomsProvider)
        .value
        ?.where((entry) => entry.id == roomId)
        .firstOrNull;
    if (listed == null ||
        (listed.name == room.name && listed.updatedAt == room.updatedAt)) {
      return;
    }
    final now = DateTime.now();
    final last = _listRefreshedAt;
    if (last != null && now.difference(last) < const Duration(seconds: 30)) {
      return;
    }
    _listRefreshedAt = now;
    ref.invalidate(hermesRoomsProvider);
  }

  /// Whether the room left the gateway's list: the reason a read fails
  /// after a disband from another app.
  Future<bool> _roomGone(HermesDesktopApiService service) async {
    try {
      final rooms = await readHermesRooms(ref, service);
      return rooms.every((room) => room.id != roomId);
    } catch (_) {
      return false;
    }
  }

  /// Sends [text], which stands in the room from now on. It throws when Hermes
  /// doesn't have it: it stands there as not sent then.
  Future<void> send(String text) => _reading(
    _sends.send(_place, text, service: _api, after: state.room == null ? null : _seq),
  );

  /// Sends the message [id] that wasn't sent once more.
  Future<void> sendAgain(String id) =>
      _reading(_sends.again(_place, id, service: _api));

  /// Lets go of the message [id] that wasn't sent.
  Future<void> dropUnsent(String id) => _sends.drop(_place, id);

  Future<void> _reading(Future<void> sent) async {
    await sent;
    if (ref.mounted) unawaited(refresh());
  }

  /// Stops the room's work; how many tasks stopped. A stop whose answer
  /// was lost is repeated as the same stop.
  Future<int> stop() async {
    final cancelId = _stopId ??= const Uuid().v4();
    final stopped = await _api.stopRoom(roomId, cancelId: cancelId);
    if (_stopId == cancelId) _stopId = null;
    unawaited(refresh());
    return stopped;
  }

  Future<void> continueDiscussion(String discussionEventId) async {
    await _api.continueRoomDiscussion(roomId, discussionEventId);
    unawaited(refresh());
  }

  /// Answers an approval (`once` / `deny`) or retries uncertain work.
  Future<void> answer(HermesRoomPendingAction action, {String? choice}) async {
    await _api.answerRoomAction(roomId, action, choice: choice);
    unawaited(refresh());
  }

  /// Waits out a read already under way: it may have read the room before
  /// a write, so the write's own read starts after it.
  Future<void> _settleReads() async {
    final pending = _refreshing;
    if (pending != null) await pending;
  }

  Future<void> rename(String name) async {
    final service = _api;
    await _names.rename(
      roomId,
      name,
      before: _said?.room.name,
      service: service,
    );
    if (!ref.mounted) return;
    ref.invalidate(hermesRoomsProvider);
    await _settleReads();
    if (_current(service)) await refresh();
  }

  /// Saves [context], which the room shows at once; returns what Hermes saved, or
  /// [context] when it did not say. The room shows it even when the read after the
  /// save fails. Refused, it is as it was, [context] is [HermesRoomView.unsaved] unless
  /// something newer was saved since, and this throws.
  Future<HermesRoomContext> saveContext(HermesRoomContext context) async {
    final service = _api;
    final contexts = _contexts;
    final drafts = _refused;
    final keep = drafts.ask(roomId);
    final saved = await contexts.change(
      over: (_) => context,
      send: () async {
        final HermesRoomContext saved;
        try {
          saved = await service.setRoomContext(roomId, context) ?? context;
        } catch (error) {
          keep((context: context, error: error));
          rethrow;
        }
        // A read under way can be from before.
        if (ref.mounted) await _settleReads();
        return saved;
      },
      taken: (_, saved) => saved,
      shows: () {
        if (!_current(service)) return;
        final said = _said;
        state = state.copyWith(
          snapshot: said == null ? null : _named(said),
          unsaved: () => drafts[roomId],
        );
      },
    );
    if (_current(service)) await refresh();
    return saved;
  }

  /// Ends the room for good: gone at once ([HermesRoomsLeaving]).
  Future<void> disband() async {
    final (place, drafts) = (_place, ref.read(hermesRoomDraftsProvider));
    await ref.read(hermesRoomsLeavingProvider.notifier).disband(roomId);
    drafts.type(place, '');
    if (ref.mounted) state = state.copyWith(gone: true);
  }
}

final hermesRoomProvider = NotifierProvider.autoDispose
    .family<HermesRoomController, HermesRoomView, String>(
      HermesRoomController.new,
    );
