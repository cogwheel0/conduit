import 'dart:async';

import 'package:clock/clock.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/providers/host_ports.dart';

/// How soon the list is read again for what the gateway tells: at once, then
/// this long after the last such read. A turn anywhere changes its session
/// every few seconds. Hermes Desktop waits as long.
const Duration kHermesSessionNewsGap = Duration(seconds: 10);

/// A list read longer ago than this is read again when somebody comes back to
/// it. The API server tells nothing of its sessions, and a gateway only while a
/// socket is open, which an idle one is not.
const Duration kHermesSessionsFresh = Duration(minutes: 1);

/// Each time the gateway's word had the session list read again: how many that
/// makes, and the sessions it named, null where it named not all. A host that
/// sends its windows the list looks then whether it changed.
final hermesSessionNewsProvider =
    NotifierProvider<HermesSessionNews, ({int count, Set<String>? named})>(
      HermesSessionNews.new,
    );

class HermesSessionNews extends Notifier<({int count, Set<String>? named})> {
  @override
  ({int count, Set<String>? named}) build() => (count: 0, named: null);

  void _tell(Set<String>? named) =>
      state = (count: state.count + 1, named: named);
}

/// When the last list read that answered was asked for, by its client.
final Expando<DateTime> _hermesSessionsReadAt = Expando(
  'hermes-sessions-read-at',
);

/// When the list was last asked for, answered or not, by its client.
final Expando<DateTime> _hermesSessionsAskedAt = Expando(
  'hermes-sessions-asked-at',
);

/// When a change was told of that nobody had the list read for.
final Expando<DateTime> _hermesSessionsChangedAt = Expando(
  'hermes-sessions-changed-at',
);

/// Whether [service]'s list was last asked for before such a change: what a
/// read that is still out brings is from before it, too.
bool _missesAChange(HermesBackendService service) {
  final changedAt = _hermesSessionsChangedAt[service];
  final askedAt = _hermesSessionsAskedAt[service];
  return changedAt != null && askedAt != null && !askedAt.isAfter(changedAt);
}

/// Begins a read of [service]'s list; the answer is to be called once it has
/// been read.
void Function() beginHermesSessionsRead(HermesBackendService service) {
  final asked = _hermesSessionsAskedAt[service] = clock.now();
  return () => _hermesSessionsReadAt[service] = asked;
}

/// The time that the reads of the list are told by.
DateTime hermesSessionsTime() => clock.now();

/// Whether [service]'s list was read, [kHermesSessionsFresh] ago or earlier.
bool _hermesSessionsAreOld(HermesBackendService? service) {
  final readAt = service == null ? null : _hermesSessionsReadAt[service];
  return readAt != null &&
      clock.now().difference(readAt) >= kHermesSessionsFresh;
}

/// Reads the session lists again if they were read long enough ago
/// ([kHermesSessionsFresh]), or before a change told of meanwhile. One never
/// asked for is left alone.
void readOldHermesSessionsAgain(ProviderContainer container) {
  if (!container.read(hermesSessionsProvider.exists)) return;
  final isOut = container.read(hermesSessionsProvider).isLoading;
  final service = container.read(hermesApiServiceProvider);
  if (service == null) return;
  if (_missesAChange(service) || !isOut && _hermesSessionsAreOld(service)) {
    _readHermesSessionsAgain(container);
  }
}

void _readHermesSessionsAgain(ProviderContainer container) => container
  ..invalidate(hermesSessionsProvider)
  ..invalidate(hermesArchivedSessionsProvider);

/// Whether a read of [service]'s list is out. One that isn't is not begun by
/// asking.
bool _isListOut(ProviderContainer container, HermesBackendService service) =>
    _hermesSessionsAskedAt[service] != _hermesSessionsReadAt[service] &&
    container.read(hermesSessionsProvider.exists) &&
    container.read(hermesSessionsProvider).isLoading;

/// Has the session lists read again as the gateway tells that sessions changed,
/// also another client's, for as long as [ref] lives.
void followHermesSessionNews(Ref ref, HermesDesktopApiService service) {
  // Through the container, as in [followHermesSessionTitles].
  final container = ref.container;
  DateTime? last;
  Timer? next;
  Set<String>? named = {};
  void read() {
    next = null;
    if (_isListOut(container, service)) {
      // Cut off by each change, one that takes long would never end. What it
      // brings can be from before this one, which is read for after it.
      next = Timer(const Duration(seconds: 1), read);
      return;
    }
    final told = named;
    named = {};
    if (container.read(appLifecycleProvider).current?.isBackground ?? false) {
      // Nobody sees it: it is read as somebody comes back.
      _hermesSessionsChangedAt[service] = clock.now();
      return;
    }
    last = clock.now();
    _readHermesSessionsAgain(container);
    container.read(hermesSessionNewsProvider.notifier)._tell(told);
  }

  final events = service.rpc.events.listen((event) {
    final news = switch (event.type) {
      'sessions.changed' => !_tellsOnlyOfRunning(service, event.payload),
      // What was told while no socket was open went unheard.
      'gateway.ready' => _hermesSessionsAreOld(service),
      _ => false,
    };
    if (!news) return;
    named = switch (_sessionsNamed(event.payload)) {
      final now? => named?.union(now),
      null => null,
    };
    if (next != null) return;
    final since = last == null ? null : clock.now().difference(last!);
    if (since == null || since >= kHermesSessionNewsGap) return read();
    next = Timer(kHermesSessionNewsGap - since, read);
  });
  ref
    ..onDispose(events.cancel)
    ..onDispose(() => next?.cancel());
}

/// The sessions that changed, or null where [payload] doesn't name them all.
Set<String>? _sessionsNamed(Map<String, dynamic> payload) {
  final changes = payload['changes'];
  if (changes is! List || changes.isEmpty) return null;
  final named = <String>{};
  for (final change in changes) {
    if (change is! Map || change['full_refresh'] == true) return null;
    for (final ids in [change['session_ids'], change['deleted_ids']]) {
      if (ids is List) named.addAll(ids.whereType<String>());
    }
  }
  return named;
}

/// The sessions that changed, where the list isn't read for them
/// ([_tellsOnlyOfRunning]); else null.
Set<String>? hermesChangedOnlyRunning(
  HermesDesktopApiService service,
  Map<String, dynamic> payload,
) => _tellsOnlyOfRunning(service, payload) ? _sessionsNamed(payload) : null;

/// Whether all that changed are sessions whose turn is followed here: they
/// change with every step, and once more as it ends. An older Hermes names none.
bool _tellsOnlyOfRunning(
  HermesDesktopApiService service,
  Map<String, dynamic> payload,
) {
  final changes = payload['changes'];
  if (changes is! List || changes.isEmpty) return false;
  return changes.every((change) {
    if (change is! Map || change['full_refresh'] == true) return false;
    final ids = change['session_ids'];
    final deleted = change['deleted_ids'];
    return (deleted is! List || deleted.isEmpty) &&
        ids is List &&
        ids.isNotEmpty &&
        ids.every(
          (id) =>
              id is String &&
              service.turnStateFor(id) == HermesDesktopTurnState.running,
        );
  });
}
