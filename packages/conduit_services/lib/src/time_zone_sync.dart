import 'dart:async';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/riverpod.dart';

import 'system_service.dart';

/// Tells the signed-in Open WebUI account's server this computer's time
/// zone ([SystemService.timeZone], from a window's handshake), as Open
/// WebUI's web app does after signing in and on every load: once for each
/// sign-in of each account, the first time both the zone and the session
/// are known. A failure is logged by the call and never retried.
final class TimeZoneSync {
  TimeZoneSync(this._container, this._system) {
    _system.onTimeZone = _soon;
    _epoch = _container.listen<Object>(
      openWebUiAuthSessionEpochProvider,
      (_, _) => _soon(),
      fireImmediately: true,
    );
  }

  final ProviderContainer _container;
  final SystemService _system;
  late final ProviderSubscription<Object> _epoch;

  /// The sessions already told, by server, user, session token and zone.
  final _told = <String>{};

  // Read after the change that called it has settled: a listener runs
  // inside the provider read that flushed it.
  void _soon() => scheduleMicrotask(_send);

  void _send() {
    final zone = _system.timeZone;
    if (zone == null || !_container.read(isAuthenticatedProvider2)) return;
    final api = _container.read(apiServiceProvider);
    final user = _container.read(currentUserProvider2)?.id;
    final token = _container.read(authTokenProvider3);
    if (api == null || user == null || token == null) return;
    final session = [
      api.serverConfig.id,
      user,
      token.hashCode,
      zone,
    ].join('\n');
    if (!_told.add(session)) return;
    unawaited(api.updateTimezone(zone));
  }

  void dispose() {
    _epoch.close();
    _system.onTimeZone = null;
  }
}
