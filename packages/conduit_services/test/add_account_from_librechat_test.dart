@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/auth/auth_state_manager.dart'
    show authStateManagerProvider;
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

/// An Open WebUI account whose session has ended.
const _signedOut = ServerConfig(
  id: 'cleo',
  name: 'Loom',
  url: 'http://127.0.0.1:9',
);

/// Three signed-in LibreChat accounts, the first in charge, and an Open WebUI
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
      ..addUser(email: 'blake@example.com', password: 'pw-blake')
      ..addUser(email: 'casey@example.com', password: 'pw-casey');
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
    for (final name in ['avery', 'blake', 'casey']) {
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

  /// Picks [accountId]; what came of it.
  Future<Object> pick(String accountId) => accounts
      .switchTo(AccountRef(accountId: accountId))
      .then<Object>((result) => result, onError: (Object e) => e);

  /// The accounts, once nothing more moves them.
  Future<AccountList> settled() async {
    await pumpEventQueue(times: 500);
    final list = await accounts.list();
    printOnFailure('$list');
    return list;
  }

  /// The addition is open, and Cancel puts [accountId] in charge without the
  /// new account.
  Future<void> expectCancelGoesBackTo(String accountId) async {
    final before = await accounts.list();
    expect(before.addingAccount, isTrue);
    final cancelled = await accounts.cancelAdd();
    expect(cancelled.outcome, isNot(AccountChangeOutcome.unchanged));
    final list = cancelled.accounts;
    expect(list.primary, PrimaryAccount.libreChat);
    expect(list.activeLibreChatAccountId, accountId);
    expect(list.addingAccount, isFalse);
    expect(list.accounts.map((a) => a.id), ['cleo']);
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

  // Open WebUI has the chats as both are picked. The first is held at the
  // first thing it changes in the credential store.
  for (final (first, second) in [
    ('LibreChat', 'dora'),
    ('LibreChat', 'cleo'),
    ('dora', 'LibreChat'),
  ]) {
    test('from Open WebUI, $first picked and then $second: the last one has '
        'the chats', () async {
      final bench = await _Bench.start(openWebUi: _signedOut);
      await bench.storage.saveServerConfigs([
        _signedOut,
        const ServerConfig(
          id: 'dora',
          name: 'Kiln',
          url: 'http://127.0.0.1:10',
        ),
      ]);
      await bench.pick('cleo');
      expect((await bench.settled()).primary, PrimaryAccount.openWebUi);
      String idOf(String name) =>
          name == 'LibreChat' ? bench.libreChat[1] : name;

      final (changing, change) = bench.secrets.hold();
      final picks = [bench.pick(idOf(first))];
      await changing;
      picks.add(bench.pick(idOf(second)));
      await pumpEventQueue(times: 200);
      change();
      expect(await Future.wait(picks), everyElement(isA<AccountChangeResult>()));

      final list = await bench.settled();
      final active = await bench.storage.getEffectiveActiveServerId();
      if (second == 'LibreChat') {
        expect(list.primary, PrimaryAccount.libreChat);
        expect(list.activeLibreChatAccountId, bench.libreChat[1]);
        expect(active, isNull);
      } else {
        expect(list.primary, PrimaryAccount.openWebUi);
        expect(active, second);
      }
    });
  }

  for (final gone in [false, true]) {
  test('Cancel leaves no other signed-in Open WebUI account in use'
      '${gone ? ', with the account to go back to gone' : ''}', () async {
    final bench = await _Bench.start();
    final ada = await bench.add(bench.owui.url);
    final (answer, signingIn) = await bench.signingIn();
    answer();
    await signingIn;
    await bench.settled();
    await bench.pick(bench.libreChat.first);
    expect(await bench.storage.getEffectiveActiveServerId(), isNull);

    await bench.add(bench.owui.url);
    if (gone) {
      await bench.accounts.remove(
        AccountRef(accountId: bench.libreChat.first, force: true),
      );
    }
    final inCharge = (await bench.settled()).activeLibreChatAccountId;
    // Its session is not even taken up in between.
    bench.secrets.touched.clear();
    final cancelled = await bench.accounts.cancelAdd();
    expect(cancelled.outcome, AccountChangeOutcome.done);

    final list = await bench.settled();
    expect(bench.secrets.touched.where((key) => key.contains(ada)), isEmpty);
    expect(list.primary, PrimaryAccount.libreChat);
    expect(list.activeLibreChatAccountId, inCharge);
    expect(list.accounts.map((a) => (a.id, a.hasSession)), [(ada, true)]);
    expect(await bench.storage.getEffectiveActiveServerId(), isNull);
  });
  }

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

  test(
    'who is in charge changes once with each switch, however often it is '
    'asked meanwhile, and with an addition only as it takes the chats',
    () async {
      final bench = await _Bench.start();
      Future<int> changes(Future<Object?> Function() step) async {
        final words = [(await bench.settled()).inCharge];
        var under = true;
        final done = step().whenComplete(() => under = false);
        while (under) {
          words.add((await bench.accounts.list()).inCharge);
          await Future<void>.delayed(Duration.zero);
        }
        await done;
        words.add((await bench.settled()).inCharge);
        return [
          for (var i = 1; i < words.length; i++)
            if (words[i] != words[i - 1]) i,
        ].length;
      }

      final [first, second, _] = bench.libreChat;
      late String added;
      for (final (what, step, count)
          in <(String, Future<Object?> Function(), int)>[
            ('to another LibreChat account', () => bench.pick(second), 1),
            ('added', () async => added = await bench.add(bench.owui.url), 0),
            ('cancelled', bench.accounts.cancelAdd, 0),
            (
              'added again',
              () async => added = await bench.add(bench.owui.url),
              0,
            ),
            (
              'signed in',
              () => bench.auth.loginWithPassword(
                const PasswordLogin(
                  username: 'ada@example.com',
                  password: 'pw-ada',
                ),
              ),
              1,
            ),
            ('to LibreChat', () => bench.pick(first), 1),
            ('and back', () => bench.pick(added), 1),
          (
            'signed in to again',
            () => bench.auth.loginWithPassword(
              const PasswordLogin(
                username: 'ada@example.com',
                password: 'pw-ada',
              ),
            ),
            1,
          ),
          (
            'its session ended',
            () => bench.container
                .read(authStateManagerProvider.notifier)
                .onTokenInvalidated(),
            1,
          ),
          ]) {
        expect(await changes(step), count, reason: what);
      }
    },
  );

  test('accounts asked for before a switch and read after it are the ones '
      'since, and no change of who is in charge', () async {
    final bench = await _Bench.start();
    await bench.settled();
    final (reached, open) = bench.secrets.holdRead(bench.libreChat.last);
    final before = bench.accounts.list();
    await reached;
    final to = await bench.accounts.switchTo(
      AccountRef(accountId: bench.libreChat[1]),
    );
    open();
    final late = await before;
    expect(late.activeLibreChatAccountId, bench.libreChat[1]);
    expect(late.inCharge, to.accounts.inCharge);
    expect((await bench.settled()).inCharge, to.accounts.inCharge);
  });

  test('a signed-out Open WebUI account picked instead ends the addition: '
      'Cancel then takes no account away', () async {
    final bench = await _Bench.start(
      openWebUi: _signedOut,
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

  // Each holds the first thing its first step does to the credential store,
  // and does the rest meanwhile.
  final orders = <String, Future<void> Function(_Bench, String adding)>{
    'another account picked and then the one in charge, while the first pick '
        'leaves the addition: the last one has the chats': (bench, adding) async {
      final [first, second, third] = bench.libreChat;
      final (leaving, leave) = bench.secrets.hold();
      final picks = [bench.pick(second)];
      await leaving;
      picks
        ..add(bench.pick(third))
        ..add(bench.pick(first));
      await pumpEventQueue(times: 200);
      leave();
      await Future.wait(picks);

      final list = await bench.settled();
      expect(list.activeLibreChatAccountId, first);
      expect(list.addingAccount, isFalse);
    },
    'the picked account signed out of meanwhile: the pick is refused, and '
        'Cancel still goes back': (bench, adding) async {
      final [first, second, _] = bench.libreChat;
      final (leaving, leave) = bench.secrets.hold();
      final pick = bench.pick(second);
      await leaving;
      final removed = bench.accounts.remove(AccountRef(accountId: second));
      await pumpEventQueue(times: 200);
      leave();
      await removed;
      expect(
        await pick,
        isA<RpcError>().having((e) => e.code, 'code', ConduitErrorCodes.notFound),
      );

      final list = await bench.settled();
      expect(list.activeLibreChatAccountId, first);
      expect(list.activeAccountId, adding);
      await bench.expectCancelGoesBackTo(first);
    },
    'the credential store refuses to let the new account go: the addition is '
        'still open, and Cancel goes back': (bench, adding) async {
      bench.secrets.refuses = true;
      final picked = await bench.pick(bench.libreChat[1]);
      bench.secrets.refuses = false;
      expect(picked, isNot(isA<AccountChangeResult>()));

      final list = await bench.settled();
      expect(list.activeLibreChatAccountId, bench.libreChat.first);
      expect(list.activeAccountId, adding);
      await bench.expectCancelGoesBackTo(bench.libreChat.first);
    },
    'an Open WebUI account picked after it: that one is in use, not put away '
        'in the place of the added one': (bench, adding) async {
      final (answer, signingIn) = await bench.signingIn();
      final (writing, write) = bench.secrets.hold('auth_token_v2');
      answer();
      await writing;
      final picks = [bench.pick(bench.libreChat[1])];
      await pumpEventQueue(times: 200);
      picks.add(bench.pick('cleo'));
      await pumpEventQueue(times: 200);
      write();
      await Future.wait([...picks, signingIn]);

      final list = await bench.settled();
      expect(list.primary, PrimaryAccount.openWebUi);
      expect(list.activeAccountId, 'cleo');
      expect(list.addingAccount, isFalse);
    },
    'the credential store refuses Cancel once: the addition is still open, '
        'and Cancel goes back the next time': (bench, adding) async {
      bench.secrets.refuses = true;
      await expectLater(bench.accounts.cancelAdd(), throwsA(anything));
      bench.secrets.refuses = false;

      expect((await bench.settled()).activeAccountId, adding);
      await bench.expectCancelGoesBackTo(bench.libreChat.first);
    },
    'another account picked while Cancel signs the new one out: the pick has '
        'the chats': (bench, adding) async {
      final (leaving, leave) = bench.secrets.hold();
      final cancelled = bench.accounts.cancelAdd();
      await leaving;
      final pick = bench.pick(bench.libreChat[1]);
      await pumpEventQueue(times: 200);
      leave();
      await cancelled;
      await pick;

      final list = await bench.settled();
      expect(list.activeLibreChatAccountId, bench.libreChat[1]);
      expect(list.addingAccount, isFalse);
      expect(list.accounts.map((a) => a.id), isNot(contains(adding)));
    },
  };
  for (final MapEntry(key: name, value: order) in orders.entries) {
    test(name, () async {
      final bench = await _Bench.start(openWebUi: _signedOut);
      await order(bench, await bench.add(bench.owui.url));
    });
  }

  test('the LibreChat account in charge picked again, and another one while '
      'the addition ends: both picks are done in turn, and the last one has '
      'the chats', () async {
    final bench = await _Bench.start();
    await bench.add(bench.owui.url);
    final [first, second, _] = bench.libreChat;
    final again = bench.accounts
        .switchTo(AccountRef(accountId: first, force: true, askedOver: first))
        .then<Object>((result) => result, onError: (Object e) => e);
    final other = await bench.accounts.switchTo(AccountRef(accountId: second));
    final told = await again;

    expect(other.accounts.activeLibreChatAccountId, second);
    expect((await bench.accounts.list()).activeLibreChatAccountId, second);
    expect(
      told,
      isA<AccountChangeResult>().having(
        (result) => result.outcome,
        'outcome',
        AccountChangeOutcome.done,
      ),
    );
  });
}

/// Secure storage that can hold a change, or refuse them.
final class _HeldStore extends InMemorySecureKeyValueStore {
  (String?, Completer<void>, Completer<void>)? _hold;

  /// Whether every change fails.
  bool refuses = false;

  /// Holds the next change (of [key], when given): the first completes as it
  /// is reached, the second lets it go on.
  (Future<void>, void Function()) hold([String? key]) {
    final reached = Completer<void>();
    final open = Completer<void>();
    _hold = (key, reached, open);
    return (reached.future, open.complete);
  }

  /// The keys written or deleted.
  final touched = <String>[];

  Future<void> _change(String key) async {
    touched.add(key);
    if (refuses) throw StateError('the credential store refused');
    if (_hold case (final held, final reached, final open)
        when held == null || held == key) {
      _hold = null;
      reached.complete();
      await open.future;
    }
  }

  (String, Completer<void>, Completer<void>)? _heldRead;

  /// Holds the next read of a key with [part] in it, as [hold] does a change.
  (Future<void>, void Function()) holdRead(String part) {
    final reached = Completer<void>();
    final open = Completer<void>();
    _heldRead = (part, reached, open);
    return (reached.future, open.complete);
  }

  @override
  Future<String?> read({required String key}) async {
    if (_heldRead case (final part, final reached, final open)
        when key.contains(part)) {
      _heldRead = null;
      final value = await super.read(key: key);
      reached.complete();
      await open.future;
      return value;
    }
    return super.read(key: key);
  }

  @override
  Future<void> write({required String key, required String? value}) async {
    await _change(key);
    await super.write(key: key, value: value);
  }

  @override
  Future<void> delete({required String key}) async {
    await _change(key);
    await super.delete(key: key);
  }
}
