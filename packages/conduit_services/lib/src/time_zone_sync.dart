import 'dart:async';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/riverpod.dart';

import 'system_service.dart';

/// Tells the signed-in Open WebUI account's server this computer's time
/// zone ([SystemService.timeZone], from a window's handshake), as Open
/// WebUI's web app does after signing in and on every load: once per
/// sign-in of each account, and again when the zone changes. An attempt is
/// never retried by itself; a failure is logged by the call.
///
/// A sign-in is told apart from the same session going on by what each
/// change of the auth session ([openWebUiAuthSessionEpochProvider]) shows:
/// an account seen signed out is told again at its next sign-in, whatever
/// its token; an account left in charge of another and taken back, never
/// signed out, is not.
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

  /// The zone last attempted for each account in its current sign-in.
  final _told = <String, String>{};

  // Read after the change that called it has settled: a listener runs
  // inside the provider read that flushed it.
  void _soon() => scheduleMicrotask(_send);

  void _send() {
    final api = _container.read(apiServiceProvider);
    if (api == null) return;
    final account = api.serverConfig.id;
    if (!_container.read(isAuthenticatedProvider2)) {
      _told.remove(account);
      return;
    }
    final zone = _system.timeZone;
    if (zone == null || _container.read(currentUserProvider2) == null) return;
    if (_told[account] == zone) return;
    _told[account] = zone;
    unawaited(api.updateTimezone(zone));
  }

  void dispose() {
    _epoch.close();
    _system.onTimeZone = null;
  }
}
