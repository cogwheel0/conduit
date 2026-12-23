@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/ports/log_sink.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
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
    String? origin,
  ]) => auth.beginWebSignIn(
    WebSignInStart(
      account: account,
      proxyCookies: cookies,
      proxyOrigin: cookies == null ? null : origin ?? owui.url,
    ),
  );

  Matcher refused(String code, String? reason) => throwsA(
    isA<RpcError>()
        .having((e) => e.code, 'code', code)
        .having((e) => e.args['reason'], 'reason', reason),
  );
  final atProxy = refused(
    ConduitErrorCodes.signInFailed,
    'proxySignInRequired',
  );

  Future<String?> savedCookie() async =>
      (await runtime.container
              .read(optimizedStorageServiceProvider)
              .getServerConfigsStrict())
          .singleWhere((config) => config.id == account)
          .customHeaders['Cookie'];

  test('refused by the proxy, it is begun again with the window\'s cookies in '
      'place of the one that ran out', () async {
    await expectLater(begin(), atProxy);
    await expectLater(begin({'_gate_0': 'half-way'}), atProxy);
    expect(owui.webSignInsAccepted, isEmpty);

    final started = await begin({
      ...passed,
      'token': 'browser-token',
      'owui-session': 'browser-session',
    });

    expect(started.approvalUrl, startsWith('${owui.url}/'));
    expect(owui.webSignInsAccepted, ['_gate_0=new-a; _gate_1=new-b']);
    // Kept only once signed in.
    expect(await savedCookie(), '_gate=old');
  });

  test('cookies of another address, or of none, are refused before anything '
      'is asked', () async {
    owui.requests.clear();
    for (final origin in ['https://elsewhere.example', '']) {
      await expectLater(
        begin(passed, origin),
        refused(ConduitErrorCodes.invalidParams, null),
      );
    }
    await expectLater(
      auth.beginWebSignIn(const WebSignInStart(proxyCookies: passed)),
      refused(ConduitErrorCodes.invalidParams, null),
    );
    expect(owui.requests, isEmpty);
  });

  test('one a sign-out ended meanwhile does not go on with them', () async {
    await expectLater(begin(), atProxy);
    await runtime.container.read(authStateManagerProvider.notifier).logout();
    await expectLater(
      begin(passed),
      refused(ConduitErrorCodes.signInFailed, 'expired'),
    );
    expect(owui.webSignInsAccepted, isEmpty);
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

  test('a server with no such page: a good token is kept, a bad one refused '
      'with words', () async {
    owui.webSignIn = false;
    await expectLater(begin(), atProxy);
    await expectLater(
      begin(passed),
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

  test('no cookie reaches a log or an error', () async {
    final said = <String>[];
    DebugLogger.sink = _Records(said);
    addTearDown(() => DebugLogger.sink = const NullLogSink());
    for (final attempt in [
      () => begin({'_gate_0': 'made-up-secret'}),
      () => begin({'_gate_0': 'made-up-secret'}, 'https://elsewhere.example'),
      () => auth.completeExternal(
        ExternalAuthCompletion(
          origin: owui.url,
          cookies: const {'_gate_0': 'made-up-secret'},
        ),
      ),
    ]) {
      try {
        await attempt();
      } on RpcError catch (error) {
        said.add('$error ${error.args} ${error.debugMessage}');
      }
    }
    expect(said, hasLength(greaterThanOrEqualTo(3)));
    expect(said.join('\n'), isNot(contains('made-up-secret')));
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
