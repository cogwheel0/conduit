@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/ports/log_sink.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// Signing in through the server's own page behind a sign-in proxy whose
/// session ran out, as the Mac's window asks for it: `auth.beginWebSignIn`,
/// refused by the proxy, then again with the cookies the window has.
void main() {
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late AuthService auth;
  late String account;

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('proxy-web-test');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    owui =
        await FakeOwuiAuthServer.start(
            users: const {
              'ada@example.com': (
                id: 'user-ada',
                name: 'Ada',
                password: 'pw-ada',
              ),
            },
            // The session the proxy takes now, in two parts.
            proxyCookie: '_gate_0=new-a; _gate_1=new-b',
          )
          ..version = '0.14.2'
          ..webSignIn = true;
    addTearDown(owui.close);
    final accounts = AccountsService(runtime.container, events: EventBus());
    addTearDown(accounts.dispose);
    auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    await auth.status();
    await accounts.list();
    // The one it kept, whole, has run out.
    final added = await accounts.add(
      AddAccount(
        server: ServerDraft(
          name: 'Gate',
          url: owui.url,
          customHeaders: const {'Cookie': '_gate=old', 'X-Team': 'blue'},
        ),
      ),
    );
    account = added.accounts.activeAccountId!;
  });

  const passed = {'_gate_0': 'new-a', '_gate_1': 'new-b'};

  Future<WebSignInStarted> begin([
    Map<String, String>? cookies,
    String? refusal,
    String? origin,
  ]) => auth.beginWebSignIn(
    WebSignInStart(
      account: account,
      proxyCookies: cookies,
      proxyOrigin: cookies == null ? null : origin ?? owui.url,
      proxyRefusal: refusal,
    ),
  );

  /// The refusal of a sign-in the proxy turned away.
  Future<String> turnedAway([
    Map<String, String>? cookies,
    String? refusal,
    String? address,
  ]) async {
    try {
      await begin(cookies, refusal);
    } on RpcError catch (error) {
      expect(error.code, ConduitErrorCodes.signInFailed);
      expect(error.args['reason'], 'proxySignInRequired');
      expect(error.args['address'], address ?? owui.url);
      return error.args['refusal']!;
    }
    fail('the proxy let it through');
  }

  Matcher refused(String code, String? reason) => throwsA(
    isA<RpcError>()
        .having((e) => e.code, 'code', code)
        .having((e) => e.args['reason'], 'reason', reason),
  );
  final expired = refused(ConduitErrorCodes.signInFailed, 'expired');

  Future<String?> savedCookie() async =>
      (await runtime.container
              .read(optimizedStorageServiceProvider)
              .getServerConfigsStrict())
          .singleWhere((config) => config.id == account)
          .customHeaders['Cookie'];

  test('refused by the proxy, it is begun again with the window\'s cookies in '
      'place of the one that ran out', () async {
    final first = await turnedAway();
    final second = await turnedAway({'_gate_0': 'half-way'}, first);
    expect(second, isNot(first));
    expect(owui.webSignInsAccepted, isEmpty);

    final started = await begin({
      ...passed,
      'token': 'browser-token',
      'owui-session': 'browser-session',
    }, second);

    expect(started.approvalUrl, startsWith('${owui.url}/'));
    expect(owui.webSignInsAccepted, ['_gate_0=new-a; _gate_1=new-b']);
    // Kept only once signed in.
    expect(await savedCookie(), '_gate=old');
  });

  test('cookies of another address, of none or of no refusal are refused '
      'before anything is asked', () async {
    final refusal = await turnedAway();
    owui.requests.clear();
    for (final origin in ['https://elsewhere.example', '']) {
      await expectLater(
        begin(passed, refusal, origin),
        refused(ConduitErrorCodes.invalidParams, null),
      );
    }
    for (final part in [
      const WebSignInStart(proxyCookies: passed),
      WebSignInStart(proxyCookies: passed, proxyOrigin: owui.url),
      WebSignInStart(proxyCookies: passed, proxyRefusal: refusal),
      WebSignInStart(proxyRefusal: refusal),
    ]) {
      await expectLater(
        auth.beginWebSignIn(part),
        refused(ConduitErrorCodes.invalidParams, null),
      );
    }
    await expectLater(begin(passed, 'made-up'), expired);
    expect(owui.requests, isEmpty);
    await expectLater(
      auth.beginWebSignIn(
        WebSignInStart(
          account: 'another-account',
          proxyCookies: passed,
          proxyOrigin: owui.url,
          proxyRefusal: refusal,
        ),
      ),
      refused(ConduitErrorCodes.sessionExpired, 'superseded'),
    );
    // None of it used the refusal up.
    await begin(passed, refusal);
  });

  test('one a sign-out ended meanwhile does not go on with them', () async {
    final refusal = await turnedAway();
    await runtime.container.read(authStateManagerProvider.notifier).logout();
    await expectLater(begin(passed, refusal), expired);
    expect(owui.webSignInsAccepted, isEmpty);
  });

  test('once the account is reached at another address, an earlier window\'s '
      'cookies go nowhere', () async {
    final elsewhere = await FakeOwuiAuthServer.start(
      users: const {},
      proxyCookie: '_gate_0=new-a; _gate_1=new-b',
    );
    addTearDown(elsewhere.close);
    elsewhere
      ..version = '0.14.2'
      ..webSignIn = true;
    final first = await turnedAway();
    // Stored, and not yet what the app reads.
    final storage = runtime.container.read(optimizedStorageServiceProvider);
    await storage.saveServerConfigs([
      for (final config in await storage.getServerConfigsStrict())
        config.id == account ? config.copyWith(url: elsewhere.url) : config,
    ]);
    owui.requests.clear();

    // Its refusal still waits: only the address stands in the way.
    await expectLater(
      begin(passed, first, elsewhere.url),
      refused(ConduitErrorCodes.invalidParams, null),
    );
    // It goes on at the new address without the cookies, whose proxy, which
    // would take them, asks in its turn.
    final second = await turnedAway(passed, first, elsewhere.url);
    await expectLater(
      begin(passed, second),
      refused(ConduitErrorCodes.invalidParams, null),
    );
    expect(owui.requests, isEmpty);
    expect(elsewhere.webSignInsAccepted, isEmpty);
    await begin(passed, second, elsewhere.url);
    expect(elsewhere.webSignInsAccepted, hasLength(1));
  });

  test('a window left early keeps the proxy\'s cookie for the password form, '
      'never Open WebUI\'s own', () async {
    final after = await auth.completeExternal(
      ExternalAuthCompletion(
        origin: owui.url,
        account: account,
        cookies: const {...passed, 'owui-session': 'browser-session'},
      ),
    );
    expect(after.isAuthenticated, isFalse);
    expect(await savedCookie(), '_gate_0=new-a; _gate_1=new-b');
  });

  test('a window that brings nothing leaves the saved cookie it was let '
      'through with', () async {
    for (final cookies in [passed, const <String, String>{}]) {
      final after = await auth.completeExternal(
        ExternalAuthCompletion(
          origin: owui.url,
          account: account,
          cookies: cookies,
        ),
      );
      expect(after.isAuthenticated, isFalse);
      expect(await savedCookie(), '_gate_0=new-a; _gate_1=new-b');
    }
  });

  test('a window let through only by what can\'t be kept is not let through, '
      'and changes nothing', () async {
    owui.proxyAlsoTakes = 'owui-session=browser-session';
    await expectLater(
      auth.completeExternal(
        ExternalAuthCompletion(
          origin: owui.url,
          account: account,
          cookies: const {'owui-session': 'browser-session'},
        ),
      ),
      refused(ConduitErrorCodes.connectionFailed, 'notOpenWebUi'),
    );
    expect(await savedCookie(), '_gate=old');
  });

  test('a token a window brings keeps the proxy\'s cookies beside it, never '
      'Open WebUI\'s own', () async {
    final signedIn = await auth.completeExternal(
      ExternalAuthCompletion(
        origin: owui.url,
        account: account,
        cookies: const {...passed, 'owui-session': 'browser-session'},
        token: owui.sessionFor('ada@example.com'),
      ),
    );
    expect(signedIn.isAuthenticated, isTrue);
    expect(await savedCookie(), '_gate_0=new-a; _gate_1=new-b');
  });

  // Nothing of a proxy's in it: what ran out goes all the same.
  for (final (what, cookies) in [
    ('only Open WebUI\'s own cookies', {'owui-session': 'browser-session'}),
    ('a cookie no request can carry', {'_gate_0': 'not a cookie'}),
    // As a cookie store keeps one: whole, in its quotes.
    ('a cookie that reads as several', {'_gate': '"x; made=up; y"'}),
    ('a value that would add a cookie', {'_gate': 'x; made=up'}),
  ]) {
    test('a window left early with $what leaves no old one behind', () async {
      owui.proxyOpen = true;
      await auth.completeExternal(
        ExternalAuthCompletion(
          origin: owui.url,
          account: account,
          cookies: cookies,
        ),
      );
      expect(await savedCookie(), isNull);
    });
  }

  test('a server with no such page: a good token is kept, a bad one refused '
      'with words', () async {
    owui.webSignIn = false;
    final refusal = await turnedAway();
    await expectLater(
      begin(passed, refusal),
      refused(ConduitErrorCodes.signInFailed, 'unsupported'),
    );
    Future<AuthSnapshot> bring(String token) => auth.completeExternal(
      ExternalAuthCompletion(
        origin: owui.url,
        account: account,
        cookies: passed,
        token: token,
      ),
    );
    await expectLater(
      bring('not-a-session'),
      refused(ConduitErrorCodes.sessionExpired, 'tokenRejected'),
    );
    final signedIn = await bring(owui.sessionFor('ada@example.com'));
    expect(signedIn.isAuthenticated, isTrue);
  });

  // As the window hears it: json_rpc_2 would send a refused request back.
  test('no secret of a refused call is in the answer or a log', () async {
    final said = <String>[];
    DebugLogger.sink = _Records(said);
    addTearDown(() => DebugLogger.sink = const NullLogSink());
    final pipe = StreamChannelController<String>(sync: true);
    final session = RpcSession(
      sessionId: 'raw',
      channel: pipe.local,
      system: SystemService(
        paths: testDaemonPaths,
        platform: 'macos',
        daemonVersion: '0.0.0-test',
        requestStop: (_) => fail('nothing here should stop the daemon'),
      ),
      events: EventBus(),
      services: () => CoreServices(auth: auth),
    );
    unawaited(session.listen());
    addTearDown(session.close);
    final answers = StreamIterator(
      pipe.foreign.stream.where((frame) => frame.contains('"id"')),
    );
    var id = 0;
    Future<Map<String, dynamic>> call(String method, Object params) async {
      pipe.foreign.sink.add(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': ++id,
          'method': method,
          'params': params,
        }),
      );
      expect(await answers.moveNext(), isTrue);
      final answer = jsonDecode(answers.current) as Map<String, dynamic>;
      expect(answer['id'], id);
      return answer;
    }

    final shaken = await call(
      ConduitMethods.systemHandshake,
      HandshakeRequest(
        protocolVersion: kConduitProtocolVersion,
        clientName: 'test',
        clientVersion: '0.0.0',
        windowKind: WindowKind.headless,
        locale: 'en',
      ),
    );
    expect(shaken['error'], isNull);
    const secret = 'made-up-secret';
    final refusal = await turnedAway();
    for (final (method, params, code)
        in <(String, Map<String, Object?>, String)>[
          (
            ConduitMethods.authBeginWebSignIn,
            {
              'proxyCookies': {'_gate_0': secret},
              'proxyOrigin': owui.url,
              'proxyRefusal': refusal,
            },
            ConduitErrorCodes.signInFailed,
          ),
          (
            ConduitMethods.authBeginWebSignIn,
            {
              'proxyCookies': {'_gate_0': secret},
            },
            ConduitErrorCodes.invalidParams,
          ),
          // One the decoder refuses.
          (
            ConduitMethods.authBeginWebSignIn,
            {'proxyCookies': secret},
            ConduitErrorCodes.invalidParams,
          ),
          (
            ConduitMethods.authCompleteExternal,
            {
              'origin': owui.url,
              'cookies': {'_gate_0': secret},
              'token': secret,
            },
            ConduitErrorCodes.connectionFailed,
          ),
          (
            ConduitMethods.authLoginWithPassword,
            {'username': 'ada@example.com', 'password': secret},
            ConduitErrorCodes.signInFailed,
          ),
          // One nobody handles.
          (
            'auth.noSuchMethod',
            {'password': secret},
            ConduitErrorCodes.unsupported,
          ),
        ]) {
      final answer = await call(method, params);
      final data = (answer['error'] as Map)['data'] as Map;
      expect(data['code'], code, reason: '$method $answer');
      expect(data['request'], isNull, reason: method);
      expect(answers.current, isNot(contains(secret)), reason: method);
    }
    expect(said, isNotEmpty);
    expect(said.join('\n'), isNot(contains(secret)));
  });
}

final class _Records implements LogSink {
  _Records(this.lines);

  final List<String> lines;

  @override
  bool get isVerbose => true;

  @override
  void write(
    LogLevel level,
    String message, {
    String? scope,
    Object? error,
    StackTrace? stackTrace,
  }) => lines.add('$level $scope $message $error $stackTrace');
}
