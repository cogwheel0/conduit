import 'dart:async';

import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/auth/proxy_renewal.dart'
    show serverConfigHasProxyCookie;
import 'package:conduit_core/auth/sign_in_failure.dart'
    show isConfirmedAuthFailure, sentToProxySignIn, turnedAwayByProxy;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show isAuthenticatedProvider2;
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/network/same_origin_redirect_interceptor.dart'
    show failedForHttps;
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

  Future<_Answer>? _question;
  Timer? _pause;

  /// What another answer said since the last question: that a proxy gave it.
  bool? _seen;

  /// Who waits for the question that the pause puts off ([askAboutRefusal]).
  Completer<_Answer>? _putOff;

  /// Sent elsewhere, but to no proxy's sign-in, or refused where the server
  /// answers anybody: not asked about again before the server itself answers.
  var _isNoSignIn = false;

  /// The next question is whether anybody at all is refused
  /// ([_askAfterRefusal]).
  var _asksForAnybody = false;

  @override
  String? build() {
    if (!ref.watch(proxySignInShownInPlaceProvider)) return null;
    // Signed out and in again with the same key, the client stays.
    ref.watch(isAuthenticatedProvider2);
    final api = ref.watch(apiServiceProvider);
    api?.onAnswered =
        ({required byProxy, required sentElsewhere, required refused}) {
          if (!byProxy) {
            _isNoSignIn = false;
            _putOff = null;
          }
          if (ask(byProxy: byProxy)) return;
          if (sentElsewhere) _askAfterRedirect();
          if (refused) _askAfterRefusal()?.ignore();
        };
    ref.onDispose(() {
      api?.onAnswered = null;
      _pause?.cancel();
      _question = _pause = _seen = _putOff = null;
      _isNoSignIn = _asksForAnybody = false;
    });
    return null;
  }

  /// Asks who is signed in where that can change what is known: one question
  /// at a time, and a pause after each. Returns whether the answer shows here:
  /// not on a host without a place for it, nor for an account signed out, or
  /// without a proxy's cookie to renew, where the page can be anybody's, a
  /// hotel's say. There a redirect has it asked ([_askAfterRedirect]), and a
  /// refusal ([_askAfterRefusal]).
  bool ask({bool byProxy = true}) {
    final api = _askable();
    if (api == null) return false;
    // The server's own answer is news only while the proxy is known to ask.
    if (byProxy || state != null) _seen = byProxy;
    _putQuestion(api).ignore();
    return true;
  }

  /// For an account without a proxy's cookie: one can have been put in front of
  /// its server since it was added. Asked only of an address that nobody else
  /// can answer for, and believed only where the answer leads to a sign-in and
  /// back ([sentToProxySignIn]). The app follows it nowhere.
  void _askAfterRedirect() {
    final api = _askableWithoutCookie();
    if (api == null) return;
    _asksForAnybody = false;
    _seen = true;
    _putQuestion(api).ignore();
  }

  /// As [_askAfterRedirect], for a refusal that is not Open WebUI's own. That
  /// can be one address alone, or a proxy in front of all: then `/health`, which
  /// the server answers for anybody, is refused, too. Null where nothing is
  /// asked.
  Future<_Answer>? _askAfterRefusal() {
    final api = _askableWithoutCookie();
    if (api == null) return null;
    if (_question == null) _asksForAnybody = true;
    _seen = true;
    return _putQuestion(api);
  }

  /// Asks what refused the session check, which was not the server, and runs
  /// [isNone] when that is no proxy asking for its sign-in and the client is
  /// still the one in use. In the pause it waits for the question put off, and
  /// for nothing once the server itself answers. False where nothing is asked.
  bool askAboutRefusal(void Function() isNone) {
    final api = ref.read(apiServiceProvider);
    final token = api?.authToken;
    var asked = _askAfterRefusal();
    if (asked != null && _question == null) {
      asked = (_putOff ??= Completer<_Answer>()).future;
    }
    asked?.then((answer) {
      if (answer != _Answer.proxy &&
          answer != _Answer.overtaken &&
          ref.mounted &&
          identical(api, ref.read(apiServiceProvider)) &&
          token == api?.authToken) {
        isNone();
      }
    }).ignore();
    return asked != null;
  }

  ApiService? _askableWithoutCookie() {
    final api = ref.read(apiServiceProvider);
    return !_isNoSignIn &&
            api != null &&
            ref.read(proxySignInShownInPlaceProvider) &&
            (api.authToken ?? '').isNotEmpty &&
            _answersForItself(api.serverConfig)
        ? api
        : null;
  }

  /// Whether what answers at [server]'s address is that server, or stands in
  /// front of it: its certificate was checked, or it is this very device.
  static bool _answersForItself(ServerConfig server) {
    final address = Uri.tryParse(server.url);
    if (address == null) return false;
    return address.isScheme('https') && !server.allowSelfSignedCertificates ||
        const {'localhost', '127.0.0.1', '::1'}.contains(address.host);
  }

  /// A refusal counts only once the server itself has answered since: whether
  /// it does, asked who is signed in after this call. Not with a proxy's answer,
  /// with none, once another client is in use, which was refused nothing, or
  /// when it is the session that the server refuses: the next sign-in may do
  /// it. Where [ask] would not ask, only that last counts against it, and a
  /// failure that is not [refused] says nothing of it. A question that was sent
  /// on to https at another port counts only for a request that was [sentOn]
  /// too: a proxy may have refused any other.
  Future<bool> serverAnswers({bool refused = true, bool sentOn = false}) async {
    final api = _askable();
    if (api == null) return !refused || await _takesTheSession(ref.read(apiServiceProvider));
    // One already out may have been answered before the refusal.
    await _question;
    if (!ref.mounted ||
        !identical(api, ref.read(apiServiceProvider)) ||
        state != null) {
      return false;
    }
    if (_question == null) {
      _pause?.cancel();
      _pause = null;
      _seen = true;
    }
    return switch (await _putQuestion(api)) {
      _Answer.server => true,
      _Answer.sentOn => sentOn,
      _ => false,
    };
  }

  /// Whether it is the server's http address that keeps something waiting: it
  /// leads to https, where neither what is sent follows nor what renews a
  /// session that has run out. A proxy that asks for its sign-in comes first.
  Future<bool> needsHttps() async {
    final api = ref.read(apiServiceProvider);
    return api != null &&
        state == null &&
        await api.leadsToHttps() &&
        ref.mounted &&
        identical(api, ref.read(apiServiceProvider)) &&
        // It may have asked meanwhile.
        state == null;
  }

  Future<bool> _takesTheSession(ApiService? api) async {
    final token = api?.authToken ?? '';
    if (api == null || token.isEmpty) return true;
    final over = await api.sessionCheck.isOver();
    return !over &&
        ref.mounted &&
        identical(api, ref.read(apiServiceProvider)) &&
        api.authToken == token;
  }

  ApiService? _askable() {
    final api = ref.read(apiServiceProvider);
    return ref.read(proxySignInShownInPlaceProvider) &&
            api != null &&
            (api.authToken ?? '').isNotEmpty &&
            (serverConfigHasProxyCookie(api.serverConfig) ||
                state == api.serverConfig.id)
        ? api
        : null;
  }

  Future<_Answer> _putQuestion(ApiService api) {
    if (_question case final question?) return question;
    if (_pause != null || _seen == null || _seen == (state != null)) {
      return Future.value(_Answer.none);
    }
    _seen = null;
    _pause = Timer(_pauseAfterQuestion, () {
      _pause = null;
      _putQuestion(api).ignore();
    });
    late final Future<_Answer> question;
    question = _question = () async {
      final answer = await _askWho(
        api,
      ).onError((_, _) => _Answer.unreadable);
      if (!identical(question, _question)) return _Answer.overtaken;
      _question = null;
      final isNoSignIn =
          answer == _Answer.noSignIn ||
          answer == _Answer.sentOn &&
              !serverConfigHasProxyCookie(api.serverConfig);
      if (isNoSignIn) _isNoSignIn = true;
      // What was seen was this question's own answer.
      if (isNoSignIn || answer == _Answer.unreadable) _seen = null;
      if (answer == _Answer.proxy) state = api.serverConfig.id;
      if (answer == _Answer.server || answer == _Answer.sessionRefused) {
        state = null;
      }
      _putQuestion(api).ignore();
      return answer;
    }();
    _putOff?.complete(question);
    _putOff = null;
    return question;
  }

  Future<_Answer> _askWho(ApiService api) async {
    if (_asksForAnybody && state == null) {
      try {
        await api.readHealthAsAnybody();
        return _Answer.noSignIn;
      } on DioException catch (error) {
        return switch (error.response?.statusCode) {
          401 || 403 => _Answer.proxy,
          _ when sentToProxySignIn(error) => _Answer.proxy,
          _ => _Answer.none,
        };
      }
    }
    try {
      await api.getCurrentUser();
      return _Answer.server;
    } catch (error) {
      if (failedForHttps(error)) return _Answer.sentOn;
      if (turnedAwayByProxy(error)) {
        return serverConfigHasProxyCookie(api.serverConfig) ||
                sentToProxySignIn(error)
            ? _Answer.proxy
            : _Answer.noSignIn;
      }
      return error is DioException && isConfirmedAuthFailure(error)
          ? _Answer.sessionRefused
          : _Answer.none;
    }
  }
}

/// Who answered the question who is signed in.
enum _Answer {
  /// Open WebUI, with the user.
  server,

  /// Open WebUI, refusing the session. That is reported as any request's
  /// refusal is, and ends the session there.
  sessionRefused,

  /// A proxy in its place.
  proxy,

  /// Somebody in its place, who leads to no proxy's sign-in, or the server,
  /// which anybody reaches.
  noSignIn,

  /// Its http address, which leads to https at another port, where the question
  /// may not follow.
  sentOn,

  /// Somebody whose answer can't be made sense of.
  unreadable,

  /// Nobody whose answer tells: none came, or the server is in trouble.
  none,

  /// Whoever it was, what was asked about is over: the account signed in anew,
  /// or another client is in use.
  overtaken,
}
