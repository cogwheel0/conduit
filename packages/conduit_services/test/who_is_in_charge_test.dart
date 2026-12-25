/// Who is in charge (`AccountList.inCharge`) over every way a switch goes:
/// however far it came when a window asks, and wherever it fails, the word
/// changes once when somebody else, or another sign-in, has the chats in the
/// end, and not at all otherwise.
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/auth/auth_state_manager.dart'
    show authStateManagerProvider;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show openWebUiSessionKeyProvider;
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/ports.dart' show InMemorySecureKeyValueStore;
import 'package:conduit_core/testing.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart' show ProviderContainer;
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// Two signed-in accounts on each side, [_Switch.from] in charge.
final class _Bench {
  _Bench(this.container, this.accounts, this.auth, this.owui, this._store);

  final ProviderContainer container;
  final AccountsService accounts;
  final AuthService auth;
  final FakeOwuiAuthServer owui;
  final _Store _store;
  late final List<String> libreChat;
  late final List<String> openWebUi;

  /// What a window knows who is in charge under, as it heard.
  final words = <String>[];

  /// What the switch wrote, in order.
  final steps = <String>[];

  static Future<_Bench> start() async {
    final temporary = Directory.systemTemp.createTempSync('in-charge-test');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final fake = FakeLibreChatServer();
    final store = _Store();
    final runtime = await startTestCore(
      temporary,
      secureStore: store,
      overrides: [libreChatHttpAdapterProvider.overrideWithValue(fake)],
    );
    addTearDown(runtime.dispose);
    final owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw'),
        'bo@example.com': (id: 'user-bo', name: 'Bo', password: 'pw'),
      },
    );
    addTearDown(owui.close);
    final container = runtime.container;
    final events = EventBus();
    final accounts = AccountsService(container, events: events);
    addTearDown(accounts.dispose);
    final bench = _Bench(
      container,
      accounts,
      AuthService(container),
      owui,
      store,
    );
    events.attach('window', (event) {
      if (event.event == ConduitEvents.accountsChanged) {
        bench.words.add(AccountsChanged.fromJson(event.payload).inCharge);
      }
    });
    final server = LibreChatServer(baseUrl: fake.baseUrl);
    bench.libreChat = [
      for (final name in ['avery', 'blake'])
        await () async {
          fake.addUser(email: '$name@example.com', password: 'pw');
          final signIn = LibreChatAuthService(server, adapter: fake);
          addTearDown(signIn.close);
          final signedIn = await signIn.signIn(
            email: '$name@example.com',
            password: 'pw',
          ) as LibreChatSignedIn;
          final saved = await container
              .read(libreChatAccountsProvider)
              .saveSignedIn(
                server: server,
                session: signedIn.session,
                activate: false,
              );
          return saved.id;
        }(),
    ];
    bench.openWebUi = [await bench.add('ada'), await bench.add('bo')];
    return bench;
  }

  Future<Object?> signIn(String name) => auth.loginWithPassword(
    PasswordLogin(username: '$name@example.com', password: 'pw'),
  );

  Future<String> add(String name) async {
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Loom', url: owui.url),
      ),
    );
    await signIn(name);
    return (await settled()).activeAccountId!;
  }

  Future<Object?> pick(String id) =>
      accounts.switchTo(AccountRef(accountId: id));

  Future<AccountList> settled() async {
    await pumpEventQueue(times: 300);
    return accounts.list();
  }

  /// Who has the chats, and in which sign-in: null where Open WebUI's isn't
  /// known, as when a saved one could not be taken up.
  ({String? id, bool hasSession, String? session}) owner(AccountList list) =>
      list.primary == PrimaryAccount.libreChat
      ? (
          id: list.activeLibreChatAccountId,
          hasSession: list.libreChatSession == LibreChatSessionPhase.signedIn,
          session: null,
        )
      : (
          id: list.activeAccountId,
          hasSession: list.accounts.any((a) => a.isActive && a.hasSession),
          session: container.read(openWebUiSessionKeyProvider),
        );

  /// Runs [change]; a window asks at each thing it writes, and the one
  /// numbered [failing] fails. How often the word changed, and whether the
  /// owner did.
  Future<({int changes, bool moved})> run(
    Future<Object?> Function() change, {
    int? failing,
  }) async {
    final before = await settled();
    final had = owner(before);
    words
      ..clear()
      ..add(before.inCharge);
    final reads = <Future<void>>[];
    Future<bool> step(String what) async {
      steps.add(what);
      final fails = steps.length - 1 == failing;
      // Not waited for to its end: it can need a lock this write is under.
      reads.add(accounts.list().then((list) => words.add(list.inCharge)));
      await pumpEventQueue(times: 30);
      return fails;
    }

    _store.step = step;
    PreferencesStore.debugOverride(
      PreferencesStore.instance,
      writeInterceptor: (_, key, value) async =>
          await step(value == null ? '$key gone' : key) ? false : null,
    );
    try {
      await change();
    } on Object catch (error) {
      if (failing == null) rethrow;
      printOnFailure('$error');
    } finally {
      _store.step = null;
      PreferencesStore.debugOverride(PreferencesStore.instance);
    }
    await Future.wait(reads);
    final after = await settled();
    words.add(after.inCharge);
    final has = owner(after);
    return (
      changes: [
        for (var i = 1; i < words.length; i++)
          if (words[i] != words[i - 1]) i,
      ].length,
      moved:
          had.id != has.id ||
          had.hasSession != has.hasSession ||
          has.session != null && had.session != has.session,
    );
  }
}

final class _Store extends InMemorySecureKeyValueStore {
  Future<bool> Function(String what)? step;
  bool unreadable = false;

  @override
  Future<String?> read({required String key}) async {
    if (unreadable) throw StateError('the credential store is locked');
    return super.read(key: key);
  }

  Future<void> _write(String key) async {
    if (await step?.call(key) ?? false) {
      throw StateError('the credential store refused');
    }
  }

  @override
  Future<void> write({required String key, required String? value}) async {
    await _write(key);
    await super.write(key: key, value: value);
  }

  @override
  Future<void> delete({required String key}) async {
    await _write('$key gone');
    await super.delete(key: key);
  }
}

typedef _Switch = ({
  String name,

  /// Put in charge first.
  String Function(_Bench) from,
  Future<void> Function(_Bench)? prepared,
  Future<Object?> Function(_Bench) change,
  int changes,
});

final _switches = <_Switch>[
  (
    name: 'LibreChat to another LibreChat account',
    from: (b) => b.libreChat.first,
    prepared: null,
    change: (b) => b.pick(b.libreChat.last),
    changes: 1,
  ),
  (
    name: 'LibreChat to Open WebUI',
    from: (b) => b.libreChat.first,
    prepared: null,
    change: (b) => b.pick(b.openWebUi.first),
    changes: 1,
  ),
  (
    name: 'Open WebUI to LibreChat',
    from: (b) => b.openWebUi.first,
    prepared: null,
    change: (b) => b.pick(b.libreChat.first),
    changes: 1,
  ),
  (
    name: 'Open WebUI to another Open WebUI account',
    from: (b) => b.openWebUi.first,
    prepared: null,
    change: (b) => b.pick(b.openWebUi.last),
    changes: 1,
  ),
  (
    name: 'signed out of Open WebUI, on to its other account',
    from: (b) => b.openWebUi.first,
    prepared: null,
    change: (b) => b.accounts.signOut(const AccountSignOut()),
    changes: 1,
  ),
  (
    name: 'signed out of LibreChat, on to its other account',
    from: (b) => b.libreChat.first,
    prepared: null,
    change: (b) => b.accounts.signOut(const AccountSignOut()),
    changes: 1,
  ),
  (
    name: 'signed in to the same Open WebUI account again',
    from: (b) => b.openWebUi.first,
    prepared: null,
    change: (b) => b.signIn('ada'),
    changes: 1,
  ),
  (
    name: 'the Open WebUI session ended by the server',
    from: (b) => b.openWebUi.first,
    prepared: null,
    change: (b) => b.container
        .read(authStateManagerProvider.notifier)
        .onTokenInvalidated(),
    changes: 1,
  ),
  (
    name: 'an account added from LibreChat signs in',
    from: (b) => b.libreChat.first,
    prepared: (b) => b.accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Loom', url: b.owui.url),
      ),
    ),
    change: (b) => b.signIn('ada'),
    changes: 1,
  ),
  (
    name: 'an account is added from LibreChat',
    from: (b) => b.libreChat.first,
    prepared: null,
    change: (b) => b.accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Loom', url: b.owui.url),
      ),
    ),
    changes: 0,
  ),
  (
    name: 'the account added from LibreChat is cancelled',
    from: (b) => b.libreChat.first,
    prepared: (b) => b.accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Loom', url: b.owui.url),
      ),
    ),
    change: (b) => b.accounts.cancelAdd(),
    changes: 0,
  ),
];

Future<_Bench> _ready(_Switch at) async {
  final bench = await _Bench.start();
  await bench.pick(at.from(bench));
  await at.prepared?.call(bench);
  return bench;
}

void main() {
  test('a credential store that can not be read ends no LibreChat sign-in, '
      'and leaves the same in charge', () async {
    final bench = await _Bench.start();
    await bench.pick(bench.libreChat.first);
    final before = await bench.settled();
    bench._store.unreadable = true;
    final locked = await bench.accounts.list();
    expect(locked.libreChatAccounts.map((a) => a.hasSession), [false, false]);
    expect(locked.inCharge, before.inCharge);
    bench._store.unreadable = false;
    expect((await bench.settled()).inCharge, before.inCharge);
  });

  for (final at in _switches) {
    test(
      '${at.name}: ${at.changes == 0 ? 'the same is' : 'one change of who '
                'is'} in charge, asked at each step',
      () async {
        final bench = await _ready(at);
        final run = await bench.run(() => at.change(bench));
        printOnFailure(
          '$run ${bench.steps}\n${bench.words}\n${bench.owner(await bench.settled())}',
        );
        expect(run.moved, at.changes == 1);
        expect(run.changes, at.changes);
      },
    );

    test('${at.name}, and each step fails once: one change where somebody '
        'else is in charge then, else none', () async {
      final wrong = <String>[];
      for (var n = 0; ; n++) {
        final bench = await _ready(at);
        final run = await bench.run(() => at.change(bench), failing: n);
        if (n >= bench.steps.length) break;
        if (run.changes != (run.moved ? 1 : 0)) {
          wrong.add('$n ${bench.steps[n]}: $run ${bench.words}');
        }
      }
      expect(wrong, isEmpty);
    });
  }
}
