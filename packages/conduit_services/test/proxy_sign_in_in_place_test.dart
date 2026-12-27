@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/auth/proxy_sign_in_needed.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

final class _Engine extends SyncEngine {
  final asked = <String>[];
  final _waits = <String, Completer<void>>{};

  /// Completes once [what] is among [asked].
  Future<void> isAsked(String what) => asked.contains(what)
      ? Future.value()
      : (_waits[what] ??= Completer<void>()).future;

  void _record(String what) {
    asked.add(what);
    _waits.remove(what)?.complete();
  }

  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<PullResult?> requestPull({required String reason}) async {
    _record('pull:$reason');
    return null;
  }

  @override
  Future<void> drainNow() async {
    _record('drain-now');
  }
}

/// A host that says in place that a sign-in proxy asks for its sign-in, as the
/// Mac does: the account stays signed in, the window is told, and what waited
/// goes once the proxy lets the app through.
void main() {
  test(
    'a proxy that asks for its sign-in keeps the account signed in, and what '
    'waited goes after the sign-in',
    () async {
      final temporary = Directory.systemTemp.createTempSync('proxy-in-place');
      addTearDown(() => temporary.deleteSync(recursive: true));
      final engine = _Engine();
      final runtime = await startTestCore(
        temporary,
        overrides: [
          proxySignInShownInPlaceProvider.overrideWithValue(true),
          syncEngineProvider.overrideWith(() => engine),
        ],
      );
      addTearDown(runtime.dispose);
      final owui = await FakeOwuiAuthServer.start(
        users: const {
          'robin@example.com': (
            id: 'user-robin',
            name: 'Robin',
            password: 'pw',
          ),
        },
      );
      addTearDown(owui.close);
      final events = EventBus();
      final accounts = AccountsService(runtime.container, events: events);
      addTearDown(accounts.dispose);
      final auth = AuthService(runtime.container, events: events);
      addTearDown(auth.dispose);
      final added = await accounts.add(
        AddAccount(
          server: ServerDraft(name: 'Harbour', url: owui.url),
        ),
      );
      final account = added.accounts.activeAccountId!;
      await auth.loginWithPassword(
        const PasswordLogin(username: 'robin@example.com', password: 'pw'),
      );
      Future<AuthSnapshot> renew(String session) => auth.renewProxy(
        ExternalAuthCompletion(
          origin: owui.url,
          cookies: {'proxy_session': session},
          account: account,
        ),
      );
      expect((await renew('first')).proxyAsks, isFalse);
      // The sign-in's own pull comes when the account's store is open.
      await engine.isAsked('pull:account-certified');

      owui
        ..proxyRefuses = true
        ..proxyAccepts = 'proxy_session=renewed';
      engine.asked.clear();
      final asks = Completer<void>();
      final watch = runtime.container.listen(proxySignInNeededProvider, (
        _,
        now,
      ) {
        if (now != null && !asks.isCompleted) asks.complete();
      });
      addTearDown(watch.close);
      final told = Completer<void>();
      addTearDown(
        events.tap((event, _, _) {
          if (event == ConduitEvents.authChanged &&
              asks.isCompleted &&
              !told.isCompleted) {
            told.complete();
          }
        }),
      );
      await ServersService(runtime.container).status();
      await told.future;

      final asked = await auth.status();
      expect(asked.proxyAsks, isTrue);
      expect(asked.phase, AuthPhase.authenticated);
      expect(asked.isAuthenticated, isTrue);

      await expectLater(renew('refused'), throwsA(isA<RpcError>()));
      final still = await auth.status();
      expect(still.proxyAsks, isTrue);
      expect(still.isAuthenticated, isTrue);
      expect(engine.asked, isEmpty);

      final renewed = await renew('renewed');
      expect(renewed.proxyAsks, isFalse);
      expect(renewed.isAuthenticated, isTrue);
      await engine.isAsked('drain-now');
      await engine.isAsked('pull:proxy-let-through');
      expect(
        engine.asked,
        unorderedEquals(['drain-now', 'pull:proxy-let-through']),
      );
      expect(
        (await runtime.container
                .read(optimizedStorageServiceProvider)
                .getServerConfigsStrict())
            .single
            .customHeaders['Cookie'],
        contains('renewed'),
      );
    },
  );
}
