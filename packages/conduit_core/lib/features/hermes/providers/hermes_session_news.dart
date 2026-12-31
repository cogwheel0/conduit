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

/// Counts each time the gateway's word had the session list read again: a host
/// that sends its windows the list looks then whether it changed.
final hermesSessionNewsProvider = NotifierProvider<HermesSessionNews, int>(
  HermesSessionNews.new,
);

class HermesSessionNews extends Notifier<int> {
  @override
  int build() => 0;

  void _count() => state++;
}

/// When the last list read that answered was asked for, by its client.
final Expando<DateTime> _hermesSessionsReadAt = Expando(
  'hermes-sessions-read-at',
);

/// Begins a read of [service]'s list; the answer is to be called once it has
/// been read.
void Function() beginHermesSessionsRead(HermesBackendService service) {
  final asked = clock.now();
  return () => _hermesSessionsReadAt[service] = asked;
}

/// How long ago the last read of [service]'s list was asked for that answered.
Duration? hermesSessionsAge(HermesBackendService? service) {
  final readAt = service == null ? null : _hermesSessionsReadAt[service];
  return readAt == null ? null : clock.now().difference(readAt);
}

/// Whether [service]'s list was read, [kHermesSessionsFresh] ago or earlier.
bool _hermesSessionsAreOld(HermesBackendService? service) {
  final age = hermesSessionsAge(service);
  return age != null && age >= kHermesSessionsFresh;
}

/// Reads the session lists again if they were read long enough ago
/// ([kHermesSessionsFresh]). One being read, or never asked for, is left alone.
void readOldHermesSessionsAgain(ProviderContainer container) {
  if (!container.read(hermesSessionsProvider.exists) ||
      container.read(hermesSessionsProvider).isLoading ||
      !_hermesSessionsAreOld(container.read(hermesApiServiceProvider))) {
    return;
  }
  _readHermesSessionsAgain(container);
}

void _readHermesSessionsAgain(ProviderContainer container) => container
  ..invalidate(hermesSessionsProvider)
  ..invalidate(hermesArchivedSessionsProvider);

/// Has the session lists read again as the gateway tells that sessions changed,
/// also another client's, for as long as [ref] lives.
void followHermesSessionNews(Ref ref, HermesDesktopApiService service) {
  // Through the container, as in [followHermesSessionTitles].
  final container = ref.container;
  DateTime? last;
  Timer? next;
  void read() {
    next = null;
    if (container.read(appLifecycleProvider).current?.isBackground ?? false) {
      // Nobody sees it: old by now, it is read as somebody comes back.
      _hermesSessionsReadAt[service] = DateTime.utc(0);
      return;
    }
    last = clock.now();
    _readHermesSessionsAgain(container);
    container.read(hermesSessionNewsProvider.notifier)._count();
  }

  final events = service.rpc.events.listen((event) {
    final news = switch (event.type) {
      'sessions.changed' => !_tellsOnlyOfRunning(service, event.payload),
      // What was told while no socket was open went unheard.
      'gateway.ready' => _hermesSessionsAreOld(service),
      _ => false,
    };
    if (!news || next != null) return;
    final since = last == null ? null : clock.now().difference(last!);
    if (since == null || since >= kHermesSessionNewsGap) return read();
    next = Timer(kHermesSessionNewsGap - since, read);
  });
  ref
    ..onDispose(events.cancel)
    ..onDispose(() => next?.cancel());
}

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
