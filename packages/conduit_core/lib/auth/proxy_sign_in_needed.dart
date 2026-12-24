import 'package:clock/clock.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/auth/proxy_renewal.dart'
    show serverConfigHasProxyCookie;
import 'package:conduit_core/auth/sign_in_failure.dart'
    show isConfirmedAuthFailure, turnedAwayByProxy;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart' show ApiService;

/// Whether this host says where the user is that a proxy asks for its sign-in
/// ([proxySignInNeededProvider]), and keeps that provider listened to. One
/// that does not shows the connection issue in place of the app, as for a
/// session the server refuses.
final proxySignInShownInPlaceProvider = Provider<bool>((ref) => false);

/// The account in use while a proxy in front of its server asks for its
/// sign-in; null otherwise. The account stays signed in: what it stored here
/// can be read, and nothing reaches its server.
final proxySignInNeededProvider = NotifierProvider<ProxySignInNeeded, String?>(
  ProxySignInNeeded.new,
);

/// Decided by one question alone, who is signed in, which [ask] puts to the
/// client in use. Every other answer can only have it asked. Another client
/// (an account, an address, a sign-in or cookies of its own) starts anew.
final class ProxySignInNeeded extends Notifier<String?> {
  /// Some proxies guard a few addresses only, or let a few through.
  static const _askInterval = Duration(seconds: 30);

  DateTime? _asked;
  int _question = 0;

  @override
  String? build() {
    final api = ref.watch(apiServiceProvider);
    _asked = null;
    _question++;
    api?.onAnswered = ({required byProxy}) {
      if (ref.mounted && byProxy != (state != null)) ask();
    };
    return null;
  }

  /// Asks who is signed in, at most every [_askInterval]. Returns whether the
  /// answer shows here: not on a host without a place for it, nor for an
  /// account signed out, or without a proxy's cookie to renew, where the page
  /// can be anybody's, a hotel's say.
  bool ask() {
    final api = ref.read(apiServiceProvider);
    if (!ref.read(proxySignInShownInPlaceProvider) ||
        api == null ||
        (api.authToken ?? '').isEmpty ||
        !serverConfigHasProxyCookie(api.serverConfig)) {
      return false;
    }
    final now = clock.now();
    final asked = _asked;
    if (asked == null || now.difference(asked) >= _askInterval) {
      _asked = now;
      _putQuestion(api, ++_question).ignore();
    }
    return true;
  }

  /// Open WebUI's own refusal is reported as any request's is, and ends the
  /// session there.
  Future<void> _putQuestion(ApiService api, int question) async {
    bool needed;
    try {
      await api.getCurrentUser();
      needed = false;
    } on DioException catch (error) {
      needed = turnedAwayByProxy(error);
      // No answer, or a server in trouble: as it was.
      if (!needed && !isConfirmedAuthFailure(error)) return;
    }
    if (!ref.mounted || question != _question) return;
    state = needed ? api.serverConfig.id : null;
  }
}
