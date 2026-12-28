import 'dart:async';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show openChatIsOnAnotherHermesConnection;
import 'package:conduit_core/features/hermes/models/hermes_room.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_list_rows.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_room_providers.dart'
    show hermesRoomsProvider;
import 'package:conduit_core/features/hermes/providers/hermes_room_seen.dart';
import 'package:conduit_core/features/hermes/providers/hermes_sessions_on_screen.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/notifications/services/notification_thread_clearer.dart'
    show
        clearHermesSessionThread,
        markingHermesSessionUnread,
        notificationsDeliveredNow;
import 'package:conduit_core/ports/delivered_notifications_port.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider;
import 'package:conduit_core/services/settings_service.dart'
    show appSettingsProvider;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:riverpod/riverpod.dart';

/// The read marks of the connection in use.
final hermesReadMarksProvider = Provider<HermesReadMarks>((ref) {
  ref.watch(hermesApiServiceProvider);
  return HermesReadMarks(ref);
});

/// Every write of a session's read state goes through here, one at a time for
/// each session: Mark as Read, Mark as Unread, Mark All as Read, and the
/// reading of what is on screen. What the person said last stands.
final class HermesReadMarks {
  HermesReadMarks(this._ref);

  /// Its own, which lasts as long as the connection: a list's goes each time
  /// it is read again.
  final Ref _ref;

  final _last = <String, Future<void>>{};

  /// When the person marked each session by itself, in [now]'s count: the marks
  /// on their way and the last one made, never one that failed.
  final _marked = <String, Set<int>>{};
  int _count = 0;

  /// Those of them that say unread, from when they were asked for: the session
  /// stays so while on screen, until it is shown again.
  final _heldUnread = <String, Set<int>>{};

  /// For a write that is as old as this moment, whenever its turn comes.
  int get now => _count;

  void shownAgain(Iterable<String> ids) => ids.forEach(_heldUnread.remove);

  bool holdsUnread(String id) => _heldUnread[id]?.isNotEmpty ?? false;

  /// Once no write asked for by now is out.
  Future<void> settled() => Future.wait([..._last.values]);

  /// Writes [session]'s read state to the gateway in use, in its turn
  /// ([_mark]). Answers whether it was written, and the connection's client
  /// while its lists are still the ones to follow.
  Future<({bool written, HermesBackendService? listing})> write(
    HermesSessionSummary session,
    bool unread, {
    Future<List<DeliveredNotification>>? shown,
    int? asOf,
    bool automatic = false,
  }) async {
    if (session.unread == null) {
      throw StateError('This Hermes server does not keep read state.');
    }
    final config = _ref.read(hermesConfigProvider.notifier);
    final admission = config.captureSessionActionAdmission();
    if (admission == null) {
      throw StateError('Hermes connection is changing. Try again.');
    }
    final service = _ref.read(hermesApiServiceProvider);
    if (service == null) return (written: false, listing: null);
    bool inUse() =>
        _ref.mounted &&
        config.sessionActionAdmissionIsCurrent(admission) &&
        identical(_ref.read(hermesApiServiceProvider), service);

    // It may land once another connection is in use, and is made all the same.
    final container = _ref.container;
    final before = unread ? null : shown ?? notificationsDeliveredNow(_ref);
    var written = false;
    Future<void> inTurn() async {
      written = await _mark(
        session.id,
        unread,
        () {
          // Its turn may have come after a switch: nothing is sent to the
          // connection left behind.
          if (!inUse()) {
            throw StateError('Another Hermes connection came into use.');
          }
          return service.setSessionFlags(session.id, unread: unread);
        },
        asOf: asOf,
        automatic: automatic,
      );
    }

    await (unread
        ? markingHermesSessionUnread(_ref, service, session.id, inTurn)
        : inTurn());
    if (written && before != null) {
      clearHermesSessionThread(container, service, session.id, before);
    }
    return (written: written, listing: written && inUse() ? service : null);
  }

  /// Runs [save], which marks session [id] on the gateway, once the writes
  /// before it are done. It is the person's word on this session, or part of
  /// one on all of them given at [asOf], or [automatic]. Answers false, with
  /// nothing saved, when the person has marked the session since.
  Future<bool> _mark(
    String id,
    bool unread,
    Future<void> Function() save, {
    int? asOf,
    bool automatic = false,
  }) async {
    final byItself = asOf == null && !automatic;
    final since = asOf ?? (automatic ? _count : ++_count);
    if (byItself) {
      (_marked[id] ??= {}).add(since);
      if (unread) (_heldUnread[id] ??= {}).add(since);
    }
    final before = _last[id];
    final done = Completer<void>();
    _last[id] = done.future;
    try {
      if (before != null) await before;
      if (!byItself && (_marked[id]?.any((mark) => mark > since) ?? false) ||
          automatic && holdsUnread(id)) {
        return false;
      }
      try {
        await save();
      } on Object {
        if (byItself) {
          _marked[id]?.remove(since);
          _heldUnread[id]?.remove(since);
        }
        rethrow;
      }
      if (byItself) _marked[id]?.removeWhere((mark) => mark < since);
      if (!unread) _heldUnread[id]?.removeWhere((mark) => mark <= since);
      return true;
    } finally {
      if (identical(_last[id], done.future)) _last.remove(id);
      done.complete();
    }
  }
}

/// Reads the Hermes sessions on screen on their gateway, as Hermes Desktop
/// reads one it opens, and again when a reply lands in one. For a host whose
/// pages draw Hermes themselves; the services do it for their windows.
final hermesShownSessionsReadProvider = Provider<void>((ref) {
  // Those being read, and those read whose list still says otherwise: a
  // gateway that keeps saying so is not asked for ever.
  final asked = <(HermesBackendService, String)>{};

  // Those no list held, asked for by themselves since they were shown.
  final lookedUp = <(HermesBackendService, String)>{};

  void read(HermesSessionSummary session) => unawaited(
    ref
        .read(hermesSessionsProvider.notifier)
        .setUnread(session, false, automatic: true)
        .then<void>(
          (_) {},
          onError: (Object error) {
            // Read again when it is next shown.
            DebugLogger.warning(
              'shown-session-read-failed',
              scope: 'hermes/sessions',
              data: {'errorType': error.runtimeType.toString()},
            );
          },
        ),
  );

  Future<void> readUnlisted(HermesBackendService service, String id) async {
    try {
      final row = await service.getSession(id);
      if (!ref.mounted ||
          row == null ||
          !identical(ref.read(hermesApiServiceProvider), service) ||
          !hermesSessionsOnScreen(ref.read).contains(id)) {
        return;
      }
      final session = HermesSessionSummary.fromJson(row);
      if (session?.id == id && session?.unread == true) read(session!);
    } on Object catch (error) {
      DebugLogger.warning(
        'shown-session-row-failed',
        scope: 'hermes/sessions',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  void readShown() {
    final service = ref.read(hermesApiServiceProvider);
    if (service == null) return;
    // Without starting the first read of either list.
    final sessions = ref.read(hermesSessionsProvider.exists)
        ? ref.read(hermesSessionsProvider)
        : null;
    final archived = ref.read(hermesArchivedSessionsProvider.exists)
        ? ref.read(hermesArchivedSessionsProvider)
        : null;
    for (final id in hermesSessionsOnScreen(ref.read)) {
      final session = hermesListedSession(
        id,
        service,
        sessions: sessions ?? const AsyncLoading(),
        archived: archived ?? const AsyncLoading(),
      );
      if (session == null) {
        // Opened from a search or an alert: no list may ever hold it.
        final mayBeListed =
            (sessions?.isLoading ?? false) || (archived?.isLoading ?? false);
        if (!mayBeListed &&
            !_openOnAnotherConnection(ref, id) &&
            lookedUp.add((service, id))) {
          unawaited(readUnlisted(service, id));
        }
        continue;
      }
      if (session.unread != true) {
        asked.remove((service, id));
        continue;
      }
      if (ref.read(hermesReadMarksProvider).holdsUnread(id) ||
          !asked.add((service, id))) {
        continue;
      }
      read(session);
    }
  }

  listenToHermesSessionsOnScreen(ref, (came) {
    ref.read(hermesReadMarksProvider).shownAgain(came);
    bool cameBack((HermesBackendService, String) read) =>
        came.contains(read.$2);
    asked.removeWhere(cameBack);
    lookedUp.removeWhere(cameBack);
    readShown();
  });
  ref
    ..listen(hermesSessionsProvider, weak: true, (_, _) => readShown())
    ..listen(hermesArchivedSessionsProvider, weak: true, (_, _) => readShown());
});

/// Whether session [id] is the open chat's, on another connection than the one
/// in use, which is told nothing of it.
bool _openOnAnotherConnection(Ref ref, String id) =>
    ref.read(activeConversationProvider)?.metadata['hermesSessionId'] == id &&
    openChatIsOnAnotherHermesConnection(ref);

/// Reads what is on screen of Hermes, its sessions and its rooms.
final hermesOnScreenReadProvider = Provider<void>((ref) {
  ref
    ..listen(hermesShownSessionsReadProvider, (_, _) {})
    ..listen(hermesShownRoomsReadProvider, (_, _) {});
});

/// Whether [session]'s row draws the unread dot. One on screen is read.
bool hermesSessionShowsUnread(
  HermesSessionSummary session, {
  required bool selected,
  required bool generating,
  required bool markingAll,
}) => session.unread == true && !selected && !generating && !markingAll;

/// Whether Mark All as Read is offered over [sessions] and [rooms], all the
/// lists show: null where neither has read state (the gateway keeps the
/// sessions', this device what it has [seen] of the rooms), false with nothing
/// to read.
bool? hermesMarkAllReadOffer(
  Iterable<HermesSessionSummary> sessions, {
  Iterable<HermesRoom> rooms = const [],
  Map<String, int> seen = const {},
}) {
  if (rooms.isEmpty && sessions.every((session) => session.unread == null)) {
    return null;
  }
  return sessions.any((session) => session.unread == true) ||
      rooms.any((room) => hermesRoomShowsUnread(room, seen, shown: false));
}

/// Mark All as Read on Hermes's side: true while one runs, when no session
/// draws its dot.
final hermesMarkAllReadProvider = NotifierProvider<HermesMarkAllRead, bool>(
  HermesMarkAllRead.new,
);

class HermesMarkAllRead extends Notifier<bool> {
  /// The run that is under way for the connection in use.
  Object? _run;

  @override
  bool build() {
    ref.watch(hermesApiServiceProvider);
    _run = null;
    return false;
  }

  /// Marks every room read as far as it was listed, kept here at once, then
  /// each session with news on the gateway, of those the lists show
  /// ([hermesListedSessions]), archived ones too, one after the other, and
  /// answers how many of those it would not mark: they keep their dot. With
  /// the rooms' marks not kept, no session is asked about. One the
  /// person marks by itself meanwhile is left as they said. It belongs to the
  /// connection in use when it is asked; another coming into use stops it
  /// before its next request. A notification that arrives while it runs stays.
  Future<int> run() async {
    final service = ref.read(hermesApiServiceProvider);
    if (service == null || state) return 0;
    final config = ref.read(hermesConfigProvider.notifier);
    final admission = config.captureSessionActionAdmission();
    if (admission == null) {
      throw StateError('Hermes connection is changing. Try again.');
    }
    bool stillInUse() =>
        ref.mounted &&
        identical(ref.read(hermesApiServiceProvider), service) &&
        config.sessionActionAdmissionIsCurrent(admission);
    void requireInUse() {
      if (!stillInUse()) {
        throw StateError('Another Hermes connection came into use.');
      }
    }

    final shown = notificationsDeliveredNow(ref);
    final marks = ref.read(hermesReadMarksProvider);
    final asOf = marks.now;
    final run = _run = Object();
    state = true;
    var notMarked = 0;
    try {
      final rooms = ref.read(hermesRoomsProvider.exists)
          ? hermesStillRead(service, ref.read(hermesRoomsProvider))
          : null;
      if (rooms != null && rooms.isNotEmpty) {
        await ref.read(hermesRoomSeenProvider.notifier).markAll({
          for (final room in rooms) room.id: ?room.latestSeq,
        }, stillWanted: requireInUse);
        requireInUse();
      }
      // A mark still on its way is older than this, and the lists may not
      // have it yet.
      await marks.settled();
      requireInUse();
      final showScheduled = ref
          .read(appSettingsProvider)
          .hermesShowScheduledSessions;
      final listed = hermesListedSessions([
        ...await hermesSessionsListedBy(service, showScheduled: showScheduled),
        ...await hermesArchivedSessionsListedBy(service),
      ], showScheduled: showScheduled);
      for (final session in listed) {
        if (session.unread != true) continue;
        requireInUse();
        try {
          await ref
              .read(hermesSessionsProvider.notifier)
              .setUnread(session, false, shown: shown, asOf: asOf);
        } on Object catch (error) {
          requireInUse();
          notMarked++;
          DebugLogger.warning(
            'mark-all-read-refused',
            scope: 'hermes/sessions',
            data: {'errorType': error.runtimeType.toString()},
          );
        }
      }
      requireInUse();
      return notMarked;
    } finally {
      if (stillInUse()) await _listAgain();
      // Also when it may not go on: only a newer run keeps it.
      if (ref.mounted && identical(_run, run)) state = false;
    }
  }

  /// Reads both lists again, so the dots are the gateway's before they show.
  Future<void> _listAgain() async {
    ref
      ..invalidate(hermesArchivedSessionsProvider)
      ..invalidate(hermesHiddenSessionsProvider)
      ..invalidate(hermesSessionsProvider);
    for (final list in [
      hermesSessionsProvider.future,
      hermesArchivedSessionsProvider.future,
    ]) {
      try {
        await ref.read(list);
      } on Object {
        // The tab says that a list could not be read.
      }
    }
  }
}
