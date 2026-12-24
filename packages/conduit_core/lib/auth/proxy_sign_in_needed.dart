import 'dart:async';

import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/auth/proxy_renewal.dart'
    show serverConfigHasProxyCookie;
import 'package:conduit_core/auth/sign_in_failure.dart'
    show isConfirmedAuthFailure, turnedAwayByProxy;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show isAuthenticatedProvider2;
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
  static const _pauseAfterQuestion = Duration(seconds: 30);

  Object? _question;
  Timer? _pause;

  /// What another answer said since the last question: that a proxy gave it.
  bool? _seen;

  @override
  String? build() {
    if (!ref.watch(proxySignInShownInPlaceProvider)) return null;
    // Signed out and in again with the same key, the client stays.
    ref.watch(isAuthenticatedProvider2);
    final api = ref.watch(apiServiceProvider);
    api?.onAnswered = ({required byProxy}) => ask(byProxy: byProxy);
    ref.onDispose(() {
      api?.onAnswered = null;
      _pause?.cancel();
      _question = _pause = _seen = null;
    });
    return null;
  }

  /// Asks who is signed in where that can change what is known: one question
  /// at a time, and a pause after each. Returns whether the answer shows here:
  /// not on a host without a place for it, nor for an account signed out, or
  /// without a proxy's cookie to renew, where the page can be anybody's, a
  /// hotel's say.
  bool ask({bool byProxy = true}) {
    final api = ref.read(apiServiceProvider);
    if (!ref.read(proxySignInShownInPlaceProvider) ||
        api == null ||
        (api.authToken ?? '').isEmpty ||
        !serverConfigHasProxyCookie(api.serverConfig)) {
      return false;
    }
    // The server's own answer is news only while the proxy is known to ask.
    if (byProxy || state != null) _seen = byProxy;
    _putQuestion(api).ignore();
    return true;
  }

  Future<void> _putQuestion(ApiService api) async {
    if (_question != null || _pause != null) return;
    if (_seen == null || _seen == (state != null)) return;
    _seen = null;
    final question = _question = Object();
    _pause = Timer(_pauseAfterQuestion, () {
      _pause = null;
      _putQuestion(api).ignore();
    });
    final needed = await _isAskedFor(api);
    if (!identical(question, _question)) return;
    _question = null;
    if (needed != null) state = needed ? api.serverConfig.id : null;
    await _putQuestion(api);
  }

  /// Null without an answer that tells: none, or a server in trouble. Open
  /// WebUI's own refusal is reported as any request's is, and ends the
  /// session there.
  static Future<bool?> _isAskedFor(ApiService api) async {
    try {
      await api.getCurrentUser();
      return false;
    } catch (error) {
      if (turnedAwayByProxy(error)) return true;
      return error is DioException && isConfirmedAuthFailure(error)
          ? false
          : null;
    }
  }
}
