import 'dart:async';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:riverpod/riverpod.dart';

import 'system_service.dart';

/// Tells the signed-in Open WebUI account's server this computer's time
/// zone, as Open WebUI's web app does after signing in and on every load.
///
/// - A send is considered whenever the auth session or the account's client
///   changes, and whenever a window's handshake names a new zone.
/// - It needs a zone ([SystemService.timeZone]), the account's client, and
///   the account signed in with a user.
/// - Each account remembers the zone last asked for in its current sign-in;
///   an account seen signed out forgets it, so its next sign-in sends again
///   whatever its token.
/// - Sends for one account go one at a time, in the order asked, so the
///   zone asked for last is the one sent last. Each goes on the account's
///   client as it is when the send starts; with none in use for the account
///   by then, the zone is forgotten instead, so the account's next client
///   sends it.
/// - Nothing is retried: a failure is only logged (by the call).
final class TimeZoneSync {
  TimeZoneSync(this._container, this._system) {
    _system.onTimeZone = _soon;
    _subscriptions = [
      _container.listen<Object>(
        openWebUiAuthSessionEpochProvider,
        (_, _) => _soon(),
        fireImmediately: true,
      ),
      // The client can come after the session that asked for it.
      _container.listen<ApiService?>(apiServiceProvider, (_, _) => _soon()),
    ];
  }

  final ProviderContainer _container;
  final SystemService _system;
  late final List<ProviderSubscription<Object?>> _subscriptions;

  /// The zone last asked for, per account, in its current sign-in, and for
  /// whom.
  final _asked = <String, (String, String)>{};

  /// The last send asked for, per account: the next one waits for it.
  final _last = <String, Future<void>>{};

  // Read after the change that called it has settled: a listener runs
  // inside the provider read that flushed it.
  void _soon() => scheduleMicrotask(_consider);

  void _consider() {
    final api = _container.read(apiServiceProvider);
    if (api == null) return;
    final account = api.serverConfig.id;
    if (!_container.read(isAuthenticatedProvider2)) {
      _asked.remove(account);
      return;
    }
    final zone = _system.timeZone;
    final user = _container.read(currentUserProvider2)?.id;
    if (zone == null || user == null) return;
    final ask = (zone, user);
    if (_asked[account] == ask) return;
    _asked[account] = ask;
    _last[account] = (_last[account] ?? Future<void>.value())
        .then((_) => _sendFor(account, ask))
        // updateTimezone logs its own failures; nothing waits on this one.
        .catchError((Object _) {});
  }

  Future<void> _sendFor(String account, (String, String) ask) async {
    final api = _container.read(apiServiceProvider);
    if (api == null || api.serverConfig.id != account) {
      if (_asked[account] == ask) _asked.remove(account);
      return;
    }
    await api.updateTimezone(ask.$1);
  }

  void dispose() {
    for (final subscription in _subscriptions) {
      subscription.close();
    }
    _system.onTimeZone = null;
  }
}
