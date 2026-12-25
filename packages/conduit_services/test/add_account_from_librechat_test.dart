@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart'
    show LibreChatAuthService, LibreChatSignedIn;
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/ports/ports.dart'
    show InMemorySecureKeyValueStore;
import 'package:conduit_core/providers/storage_providers.dart'
    show optimizedStorageServiceProvider;
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/testing.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart' show ProviderContainer;
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// Two signed-in LibreChat accounts, the first in charge, and an Open WebUI
/// server with one user.
final class _Bench {
  _Bench._(
    this.container,
    this.storage,
    this.accounts,
    this.auth,
    this.owui,
    this.libreChat,
    this.secrets,
  );

  final ProviderContainer container;
  final OptimizedStorageService storage;
  final AccountsService accounts;
  final AuthService auth;
  final FakeOwuiAuthServer owui;
  final List<String> libreChat;
  final _HeldStore secrets;

  /// With [openWebUi], an Open WebUI account whose session has ended.
  static Future<_Bench> start({ServerConfig? openWebUi}) async {
    final temporary = Directory.systemTemp.createTempSync('adding-test');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final fake = FakeLibreChatServer()
      ..addUser(email: 'avery@example.com', password: 'pw-avery')
      ..addUser(email: 'blake@example.com', password: 'pw-blake');
    final secrets = _HeldStore();
    final runtime = await startTestCore(
      temporary,
      secureStore: secrets,
      overrides: [libreChatHttpAdapterProvider.overrideWithValue(fake)],
    );
    addTearDown(runtime.dispose);
    final storage = runtime.container.read(optimizedStorageServiceProvider);
    if (openWebUi != null) {
      await storage.saveServerConfigs([openWebUi]);
      await storage.setActiveServerId(openWebUi.id);
      await storage.bindAccountUser(openWebUi.id, 'user-cleo');
    }
    final owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    addTearDown(owui.close);
    final server = LibreChatServer(baseUrl: fake.baseUrl);
    final saved = <String>[];
    for (final name in ['avery', 'blake']) {
      final signIn = LibreChatAuthService(server, adapter: fake);
      addTearDown(signIn.close);
      final signedIn = await signIn.signIn(
        email: '$name@example.com',
        password: 'pw-$name',
      ) as LibreChatSignedIn;
      saved.add(
        (await runtime.container.read(libreChatAccountsProvider).saveSignedIn(
          server: server,
          session: signedIn.session,
          activate: false,
        )).id,
      );
    }
    final accounts = AccountsService(runtime.container, events: EventBus());
    addTearDown(accounts.dispose);
    await accounts.switchTo(AccountRef(accountId: saved.first));
    return _Bench._(
      runtime.container,
      storage,
      accounts,
      AuthService(runtime.container),
      owui,
      saved,
      secrets,
    );
  }

  /// Begins adding an account on [url]; its id.
  Future<String> add(String url) async {
    final before = {for (final a in (await accounts.list()).accounts) a.id};
    final added = await accounts.add(
      AddAccount(server: ServerDraft(name: 'Fake', url: url)),
    );
    expect(added.accounts.addingAccount, isTrue);
    return added.accounts.accounts
        .singleWhere((account) => !before.contains(account.id))
        .id;
  }

  /// Signs in to the account being added, up to where the server is asked:
  /// the first answers it, the second is what came of it.
  Future<(void Function(), Future<Object?>)> signingIn() async {
    final answered = Completer<void>();
    final asked = Completer<void>();
    owui
      ..hold = answered.future
      ..onHeld = asked;
    final ended = auth
        .loginWithPassword(
          const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
        )
        .then<Object?>((snapshot) => snapshot, onError: (Object e) => e);
    await asked.future;
    return (
      () {
        owui.hold = null;
        answered.complete();
      },
      ended,
    );
  }
}

/// An Open WebUI account added while a LibreChat account has the chats, and
/// another account picked before the new one is signed in.
void main() {
  for (final (another, force) in [(true, false), (true, true), (false, false)]) {
    test('${another ? 'another' : 'the same'} LibreChat account picked'
        '${force ? ' with Switch Anyway' : ''} while '
        'an Open WebUI account added from there is being signed in to keeps '
        'the chats, and the new one stays signed out', () async {
      final bench = await _Bench.start();
      await bench.add(bench.owui.url);
      final (answer, signingIn) = await bench.signingIn();

      final picked = another ? bench.libreChat.last : bench.libreChat.first;
      final switched = bench.accounts.switchTo(
        AccountRef(
          accountId: picked,
          force: force,
          askedOver: force ? bench.libreChat.first : null,
        ),
      );
      await pumpEventQueue(times: 200);
      answer();
      expect((await switched).outcome, AccountChangeOutcome.done);
      final ended = await signingIn;
      await pumpEventQueue(times: 500);

      final list = await bench.accounts.list();
      printOnFailure('$ended\n$list');
      expect(ended, isNot(
        isA<AuthSnapshot>().having((s) => s.isAuthenticated, 'signed in', isTrue),
      ));
      expect(list.primary, PrimaryAccount.libreChat);
      expect(list.activeLibreChatAccountId, picked);
      expect(list.addingAccount, isFalse);
      expect(
        list.accounts.map((a) => (a.isActive, a.hasSession, a.user)),
        [(false, false, null)],
      );
    });
  }

  // A sign-in that ends before the switch gets to it is done: that account
  // stays signed in, for later.
  test('a LibreChat account picked just as the sign-in ends keeps the chats, '
      'and the new account stays signed in', () async {
    final bench = await _Bench.start();
    await bench.add(bench.owui.url);
    final (answer, signingIn) = await bench.signingIn();
    // The sign-in's last write.
    final (writing, write) = bench.secrets.hold('auth_token_v2');
    answer();
    await writing;

    final picked = bench.libreChat.last;
    var switched = false;
    final switching = bench.accounts
        .switchTo(AccountRef(accountId: picked))
        .whenComplete(() => switched = true);
    await pumpEventQueue(times: 200);
    expect(switched, isFalse);
    write();
    expect((await switching).outcome, AccountChangeOutcome.done);
    final ended = await signingIn;
    await pumpEventQueue(times: 500);

    final list = await bench.accounts.list();
    printOnFailure('$ended\n$list');
    expect(
      ended,
      isA<AuthSnapshot>().having((s) => s.isAuthenticated, 'signed in', isTrue),
    );
    expect(list.primary, PrimaryAccount.libreChat);
    expect(list.activeLibreChatAccountId, picked);
    expect(list.addingAccount, isFalse);
    expect(
      list.accounts.map((a) => (a.isActive, a.hasSession)),
      [(false, true)],
    );
  });

  test('one LibreChat account after another is another in charge, and the '
      'same one read again is not', () async {
    final bench = await _Bench.start();
    final first = (await bench.accounts.list()).inCharge;
    expect(first, isNotEmpty);
    bench.container.invalidate(libreChatSessionProvider);
    await pumpEventQueue(times: 200);
    expect((await bench.accounts.list()).inCharge, first);
    final second = await bench.accounts.switchTo(
      AccountRef(accountId: bench.libreChat.last),
    );
    expect(second.accounts.activeAccountId, isNull);
    expect(second.accounts.inCharge, isNot(first));
  });

  test('a signed-out Open WebUI account picked instead ends the addition: '
      'Cancel then takes no account away', () async {
    final bench = await _Bench.start(
      openWebUi: const ServerConfig(
        id: 'cleo',
        name: 'Loom',
        url: 'http://127.0.0.1:9',
      ),
    );
    const signedOut = 'cleo';
    final adding = await bench.add(bench.owui.url);

    final picked = await bench.accounts.switchTo(
      AccountRef(accountId: signedOut),
    );
    expect(picked.accounts.activeAccountId, signedOut);
    expect(picked.accounts.addingAccount, isFalse);

    final cancelled = await bench.accounts.cancelAdd();
    expect(cancelled.outcome, AccountChangeOutcome.unchanged);
    expect(
      cancelled.accounts.accounts.map((account) => account.id),
      unorderedEquals([signedOut, adding]),
    );
    expect(cancelled.accounts.activeAccountId, signedOut);
  });

  test('the LibreChat account in charge picked again, and another one while '
      'the addition ends: the last one picked has the chats, and neither is '
      'told otherwise', () async {
    final bench = await _Bench.start();
    await bench.add(bench.owui.url);
    final [first, second] = bench.libreChat;
    final again = bench.accounts
        .switchTo(AccountRef(accountId: first, force: true, askedOver: first))
        .then<Object>((result) => result, onError: (Object e) => e);
    final other = await bench.accounts.switchTo(AccountRef(accountId: second));
    final told = await again;

    expect(other.accounts.activeLibreChatAccountId, second);
    expect((await bench.accounts.list()).activeLibreChatAccountId, second);
    expect(told, isA<RpcError>());
  });
}

/// Secure storage that can hold one write.
final class _HeldStore extends InMemorySecureKeyValueStore {
  (String, Completer<void>, Completer<void>)? _hold;

  /// Holds the next write of [key]: the first completes as it is reached, the
  /// second lets it go on.
  (Future<void>, void Function()) hold(String key) {
    final reached = Completer<void>();
    final open = Completer<void>();
    _hold = (key, reached, open);
    return (reached.future, open.complete);
  }

  @override
  Future<void> write({required String key, required String? value}) async {
    if (_hold case (final held, final reached, final open) when held == key) {
      _hold = null;
      reached.complete();
      await open.future;
    }
    await super.write(key: key, value: value);
  }
}
