import 'dart:async';

import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/notifications/services/notification_thread_clearer.dart'
    show clearHermesSessionThread, notificationsDeliveredNow;
import 'package:conduit_core/providers/app_providers.dart'
    show shownHermesSessionsProvider;
import 'package:conduit_core/services/settings_service.dart'
    show appSettingsProvider;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:riverpod/riverpod.dart';

/// Sessions of the connection in use marked unread here: they stay so while
/// on screen, until they are shown again.
final hermesUnreadHereProvider = Provider<Set<String>>((ref) {
  ref.watch(hermesApiServiceProvider);
  return <String>{};
});

/// Reads the Hermes sessions on screen on their gateway, as Hermes Desktop
/// reads one it opens, and again when a reply lands in one. For a host whose
/// pages draw Hermes themselves; the services do it for their windows.
final hermesShownSessionsReadProvider = Provider<void>((ref) {
  // Those being read, and those read whose list still says otherwise: a
  // gateway that keeps saying so is not asked for ever.
  final asked = <(HermesBackendService, String)>{};

  void readShown() {
    final service = ref.read(hermesApiServiceProvider);
    if (service == null || !ref.read(hermesSessionsProvider.exists)) return;
    final unreadHere = ref.read(hermesUnreadHereProvider);
    for (final id in {...ref.read(shownHermesSessionsProvider).values}) {
      final session = hermesListedSession(
        id,
        service,
        sessions: ref.read(hermesSessionsProvider),
        archived: ref.read(hermesArchivedSessionsProvider.exists)
            ? ref.read(hermesArchivedSessionsProvider)
            : const AsyncLoading(),
      );
      if (session?.unread != true) {
        asked.remove((service, id));
        continue;
      }
      if (unreadHere.contains(id) || !asked.add((service, id))) continue;
      unawaited(
        ref
            .read(hermesSessionsProvider.notifier)
            .setUnread(session!, false)
            .catchError((Object error) {
              // Read again when it is next shown.
              DebugLogger.warning(
                'shown-session-read-failed',
                scope: 'hermes/sessions',
                data: {'errorType': error.runtimeType.toString()},
              );
            }),
      );
    }
  }

  ref
    ..listen(shownHermesSessionsProvider, (before, now) {
      final came = {...now.values}.difference({...?before?.values});
      ref.read(hermesUnreadHereProvider).removeAll(came);
      asked.removeWhere((read) => came.contains(read.$2));
      readShown();
    })
    ..listen(hermesSessionsProvider, weak: true, (_, _) => readShown());
});

/// Whether [session]'s row draws the unread dot. One on screen is read.
bool hermesSessionShowsUnread(
  HermesSessionSummary session, {
  required bool selected,
  required bool generating,
  required bool markingAll,
}) => session.unread == true && !selected && !generating && !markingAll;

/// Whether Mark All as Read is offered over [sessions], every session the
/// list holds: null where the gateway keeps no read state, false with
/// nothing to read.
bool? hermesMarkAllReadOffer(Iterable<HermesSessionSummary> sessions) {
  final kept = sessions.where((session) => session.unread != null);
  return kept.isEmpty ? null : kept.any((session) => session.unread == true);
}

/// Mark All as Read on Hermes's side: true while one runs, when no session
/// draws its dot.
final hermesMarkAllReadProvider = NotifierProvider<HermesMarkAllRead, bool>(
  HermesMarkAllRead.new,
);

class HermesMarkAllRead extends Notifier<bool> {
  @override
  bool build() {
    ref.watch(hermesApiServiceProvider);
    return false;
  }

  /// Marks each session with news read on the gateway, archived ones too,
  /// one after the other, and answers how many it would not mark: they keep
  /// their dot. It belongs to the connection in use when it is asked;
  /// another coming into use stops it before its next request. A
  /// notification that arrives while it runs stays.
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
    state = true;
    var notMarked = 0;
    try {
      final listed = [
        ...await hermesSessionsListedBy(
          service,
          showScheduled: ref
              .read(appSettingsProvider)
              .hermesShowScheduledSessions,
        ),
        ...await hermesArchivedSessionsListedBy(service),
      ];
      for (final session in listed) {
        if (session.unread != true) continue;
        requireInUse();
        try {
          await service.setSessionFlags(session.id, unread: false);
        } on Object catch (error) {
          requireInUse();
          notMarked++;
          DebugLogger.warning(
            'mark-all-read-refused',
            scope: 'hermes/sessions',
            data: {'errorType': error.runtimeType.toString()},
          );
          continue;
        }
        requireInUse();
        ref.read(hermesUnreadHereProvider).remove(session.id);
        clearHermesSessionThread(ref, service, session.id, shown);
      }
      return notMarked;
    } finally {
      if (stillInUse()) {
        await _listAgain();
        if (stillInUse()) state = false;
      }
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
