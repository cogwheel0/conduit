/// Who is in charge (`AccountList.inCharge`) over every way a switch goes:
/// however far it came when a window asks, and wherever it fails, the word
/// changes once when somebody else, or another sign-in, has the chats in the
/// end, and not at all otherwise. And somebody saved is in charge after a
/// failure too, unless nobody is saved.
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart'
    show authStateManagerProvider;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show authActionsProvider, openWebUiSessionKeyProvider;
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/ports.dart' show InMemorySecureKeyValueStore;
import 'package:conduit_core/providers/primary_account_switcher.dart'
    show PrimarySwitchResult, primaryAccountSwitcherProvider;
import 'package:conduit_core/testing.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart' show ProviderContainer;
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// Two signed-in accounts on each side, [_Switch.from] in charge.
final class _Bench {
  _Bench(
    this.container,
    this.accounts,
    this.auth,
    this.owui,
    this.libreChatServer,
    this._store,
  );

  final ProviderContainer container;
  final AccountsService accounts;
  final AuthService auth;
  final FakeOwuiAuthServer owui;
  final FakeLibreChatServer libreChatServer;
  final _Store _store;
  late final List<String> libreChat;
  late final List<String> openWebUi;

  /// Who is in charge as a window heard it, and as it read it.
  final heard = <String>[];
  final read = <String>[];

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
        'cleo@example.com': (id: 'user-cleo', name: 'Cleo', password: 'pw'),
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
      fake,
      store,
    );
    events.attach('window', (event) {
      if (event.event == ConduitEvents.accountsChanged) {
        bench.heard.add(AccountsChanged.fromJson(event.payload).inCharge);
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
  /// numbered [failing] fails. How often the word changed for a window that
  /// asks and for one that only hears, whether the last it heard is the one it
  /// would read, whether each it read stood for one account only, and whether
  /// another owner has the chats.
  Future<({int read, int heard, bool told, bool paired, bool moved})> run(
    Future<Object?> Function() change, {
    int? failing,
  }) async {
    final before = await settled();
    final had = owner(before);
    for (final words in [heard, read]) {
      words
        ..clear()
        ..add(before.inCharge);
    }
    final reads = <Future<void>>[];
    final named = {before.inCharge: had.id};
    var paired = true;
    Future<bool> step(String what) async {
      steps.add(what);
      final fails = steps.length - 1 == failing;
      // Not waited for to its end: it can need a lock this write is under.
      reads.add(
        accounts.list().then((list) {
          read.add(list.inCharge);
          final id = owner(list).id;
          if (id == null) return;
          paired &= named.putIfAbsent(list.inCharge, () => id) == id;
        }),
      );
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
    read.add(after.inCharge);
    final has = owner(after);
    int changes(List<String> words) => [
      for (var i = 1; i < words.length; i++)
        if (words[i] != words[i - 1]) i,
    ].length;
    return (
      read: changes(read),
      heard: changes(heard),
      told: heard.last == after.inCharge,
      paired: paired,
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
  Completer<void>? _nextSession;

  /// Holds the next read of a saved session until completed.
  Completer<void> holdNextSession() => _nextSession = Completer<void>();

  @override
  Future<String?> read({required String key}) async {
    if (key.startsWith('librechat_session')) {
      final held = _nextSession;
      _nextSession = null;
      await held?.future;
    }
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
    name: 'an account is added from Open WebUI',
    from: (b) => b.openWebUi.first,
    prepared: null,
    change: (b) => b.accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Loom', url: b.owui.url),
      ),
    ),
    changes: 1,
  ),
  (
    name: 'the account added from Open WebUI is cancelled',
    from: (b) => b.openWebUi.first,
    prepared: (b) => b.accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Loom', url: b.owui.url),
      ),
    ),
    change: (b) => b.accounts.cancelAdd(),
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

const _parts = 4;

Future<_Bench> _ready(_Switch at) async {
  final bench = await _Bench.start();
  await bench.pick(at.from(bench));
  await at.prepared?.call(bench);
  return bench;
}

void main() {
  test('a LibreChat account signed in to again needs no sign-in while its '
      'session is read', () async {
    final bench = await _Bench.start();
    final id = bench.libreChat.first;
    await bench.pick(id);
    final container = bench.container;
    final live = container.read(libreChatSessionProvider).requireValue
        as LibreChatSignedInState;
    final session = live.handle.current!;
    await live.handle.end();
    check((await bench.settled()).libreChatSession)
        .equals(LibreChatSessionPhase.needsSignIn);
    final signedOut = await bench.settled();

    final reading = bench._store.holdNextSession();
    addTearDown(() => reading.isCompleted ? null : reading.complete());
    await container
        .read(libreChatAccountsProvider)
        .saveSignedIn(server: live.account.server, session: session);
    final using = bench.accounts.useLibreChat(id);
    await pumpEventQueue(times: 300);
    final list = await bench.accounts.list();
    check(list.libreChatSession).equals(LibreChatSessionPhase.loading);
    check(list.inCharge).equals(signedOut.inCharge);

    reading.complete();
    check((await using).outcome).equals(AccountChangeOutcome.alreadyActive);
    final after = await bench.settled();
    check(after.libreChatSession).equals(LibreChatSessionPhase.signedIn);
    check(after.inCharge).not((it) => it.equals(signedOut.inCharge));
  });

  test('a credential store that can not be read ends no LibreChat sign-in, '
      'and leaves the same in charge', () async {
    final bench = await _Bench.start();
    await bench.pick(bench.libreChat.first);
    final before = await bench.settled();
    bench._store.unreadable = true;
    final locked = await bench.accounts.list();
    check(
      locked.libreChatAccounts.map((a) => a.hasSession),
    ).deepEquals([false, false]);
    check(locked.inCharge).equals(before.inCharge);
    bench._store.unreadable = false;
    check((await bench.settled()).inCharge).equals(before.inCharge);
  });

  // A window can't tell it by whether the account has a session: with a saved
  // sign-in the list says that it has one all along, also once that is refused.
  for (final refused in [false, true]) {
    test('another person who signs in to an account whose session ended'
        '${refused ? ', and whose saved sign-in was refused,' : ''} is another '
        'in charge of it', () async {
      final bench = await _Bench.start();
      final id = bench.openWebUi.first;
      await bench.pick(id);
      await bench.settled();
      if (refused) bench.owui.changePassword('ada@example.com', 'another');
      bench.owui.revokeSessions();
      await bench.container
          .read(authStateManagerProvider.notifier)
          .onTokenInvalidated();
      final ended = await bench.settled();
      check(
        bench.container.read(openWebUiSessionKeyProvider),
      ).which((it) => refused ? it.isNull() : it.isNotNull());
      check(ended.accounts.singleWhere((a) => a.id == id).hasSession).isTrue();

      await bench.signIn('cleo');
      final after = await bench.settled();
      check(after.activeAccountId).equals(id);
      check(after.inCharge).not((it) => it.equals(ended.inCharge));
      check(bench.heard.last).equals(after.inCharge);
    });
  }

  // An editor keeps a note's unsaved words while another account is in charge.
  for (final (name, atHome) in [
    ('somebody else signed in to the other account', false),
    ('somebody else signed in to its own account', true),
  ]) {
    test('a note opened before $name is '
        '${atHome ? 'refused' : 'saved once its account is back'}', () async {
      final bench = await _Bench.start();
      final [mine, other] = bench.openWebUi;
      final notes = NotesService(bench.container);
      addTearDown(notes.dispose);
      await bench.pick(mine);
      await bench.settled();
      final made = await notes.save(const NoteSave(title: 'Beds'));
      Future<NoteDetail> save(String words) => notes.save(
        NoteSave(id: made.summary.id, title: 'Beds', markdown: words, accountId: mine),
      );
      await save('Peas');

      if (!atHome) await bench.pick(other);
      await bench.settled();
      await bench.container
          .read(authStateManagerProvider.notifier)
          .onTokenInvalidated();
      await bench.settled();
      await bench.signIn('cleo');
      check((await bench.settled()).activeAccountId)
          .equals(atHome ? mine : other);
      if (!atHome) {
        await bench.pick(mine);
        await bench.settled();
      }

      if (atHome) {
        await check(save('Peas and beans')).throws<RpcError>(
          (it) => it
              .has((e) => e.args['reason'], 'reason')
              .equals('account'),
        );
      } else {
        final saved = await save('Peas and beans');
        check(saved.markdown.trim()).equals('Peas and beans');
      }
    });
  }

  // Its server is slow to answer while other accounts are picked.
  for (final (name, from, leaves, next, picks) in [
    ('a LibreChat account not in charge', 'L0', 'L1', null, ['O0', 'L0']),
    ('an Open WebUI account not in charge', 'O0', 'O1', null, ['L0']),
    ('the LibreChat account in charge', 'L0', 'L0', 'L1', ['O0', 'L1']),
    ('the Open WebUI account in charge', 'O0', 'O0', 'O1', ['L0']),
  ]) {
    test('over a slow sign-out of $name, it is gone, and each account picked '
        'is another in charge at once', () async {
      final bench = await _Bench.start();
      String id(String at) =>
          (at[0] == 'L' ? bench.libreChat : bench.openWebUi)[int.parse(at[1])];
      await bench.pick(id(from));
      final words = [(await bench.settled()).inCharge];
      final asked = Completer<void>();
      final answer = Completer<void>();
      bench.libreChatServer.beforeAnswer = (request) async {
        if (!request.path.endsWith('/logout')) return;
        asked.complete();
        await answer.future;
      };
      if (leaves[0] == 'O') {
        bench.owui
          ..hold = answer.future
          ..onHeld = asked;
      }
      final leaving = bench.accounts.remove(
        AccountRef(accountId: id(leaves), force: true),
      );
      await asked.future;
      bench.owui.hold = null;
      if (next != null) {
        // Done with its server still to answer.
        await leaving;
        final list = await bench.settled();
        check(bench.owner(list).id).equals(id(next));
        check(words).not((it) => it.contains(list.inCharge));
        words.add(list.inCharge);
      }
      await check(bench.pick(id(leaves))).throws<RpcError>(
        (it) =>
            it.has((e) => e.code, 'code').equals(ConduitErrorCodes.notFound),
      );
      for (final pick in picks) {
        final list =
            (await bench.pick(id(pick)) as AccountChangeResult).accounts;
        check(bench.owner(list).id).equals(id(pick));
        check(words).not((it) => it.contains(list.inCharge));
        await pumpEventQueue(times: 50);
        check(bench.heard.last).equals(list.inCharge);
        words.add(list.inCharge);
      }
      answer.complete();
      await leaving;
      check((await bench.settled()).inCharge).equals(words.last);
      check(bench.heard.last).equals(words.last);
    });
  }

  test('a LibreChat account picked as a sign-in to Open WebUI ends has the '
      'chats', () async {
    final bench = await _Bench.start();
    await bench.pick(bench.openWebUi.first);
    await bench.settled();
    Future<PrimarySwitchResult>? picked;
    final was = bench.container.read(openWebUiSessionKeyProvider);
    final signedIn = bench.container.listen(openWebUiSessionKeyProvider, (
      _,
      now,
    ) {
      if (now != null && now != was) {
        picked ??= bench.container
            .read(primaryAccountSwitcherProvider)
            .useLibreChat(bench.libreChat.first, force: true);
      }
    });
    addTearDown(signedIn.close);
    // As the phones sign in.
    await bench.container
        .read(authActionsProvider)
        .login('ada@example.com', 'pw', rememberCredentials: true);
    check(picked).isNotNull();
    await picked;
    final after = await bench.settled();
    check(bench.owner(after).id).equals(bench.libreChat.first);
  });

  test('a new sign-in to the account in charge is another, also while a '
      'server is slow to sign another account out', () async {
    final bench = await _Bench.start();
    await bench.pick(bench.libreChat.first);
    final answer = Completer<void>();
    addTearDown(() => answer.isCompleted ? null : answer.complete());
    bench.libreChatServer.beforeAnswer = (request) async {
      if (request.path.endsWith('/logout')) await answer.future;
    };
    final leaving = bench.accounts.remove(
      AccountRef(accountId: bench.libreChat.first, force: true),
    );
    await bench.pick(bench.openWebUi.first);
    final first = await bench.settled();
    await bench.signIn('ada');
    final again = await bench.settled();
    check(bench.owner(again).id).equals(bench.owner(first).id);
    check(again.inCharge).not((it) => it.equals(first.inCharge));
    answer.complete();
    await leaving;
    check((await bench.settled()).inCharge).equals(again.inCharge);
    check(bench.heard.last).equals(again.inCharge);
  });

  test(
    'there and back, picked at once: another is in charge all the same',
    () async {
      final bench = await _Bench.start();
      await bench.pick(bench.libreChat.first);
      final before = await bench.settled();
      await Future.wait([
        bench.pick(bench.libreChat.last),
        bench.pick(bench.libreChat.first),
      ]);
      final after = await bench.settled();
      check(bench.owner(after)).equals(bench.owner(before));
      check(after.inCharge).not((it) => it.equals(before.inCharge));
      check(bench.heard.last).equals(after.inCharge);
    },
  );

  for (final at in _switches) {
    test(
      '${at.name}: ${at.changes == 0 ? 'the same is' : 'one change of who '
                'is'} in charge, asked at each step',
      () async {
        final bench = await _ready(at);
        final run = await bench.run(() => at.change(bench));
        printOnFailure('$run ${bench.steps}\n${bench.read}\n${bench.heard}');
        check(run).equals((
          read: at.changes,
          heard: at.changes,
          told: true,
          paired: true,
          moved: at.changes == 1,
        ));
      },
    );

    // Each step needs a core of its own, too many starts for one test's time.
    for (var part = 0; part < _parts; part++) {
      test('${at.name}, and each step fails once: somebody is in charge, and '
          'one change where it is somebody else (${part + 1} of $_parts)', () async {
        final wrong = <String>[];
        for (var n = part; ; n += _parts) {
          final bench = await _ready(at);
          final run = await bench.run(() => at.change(bench), failing: n);
          if (n >= bench.steps.length) break;
          final changes = run.moved ? 1 : 0;
          if (run.read != changes ||
              run.heard != changes ||
              !run.told ||
              !run.paired) {
            wrong.add('$n ${bench.steps[n]}: $run');
          }
          final list = await bench.settled();
          if (bench.owner(list).id == null &&
              (list.accounts.isNotEmpty || list.libreChatAccounts.isNotEmpty)) {
            wrong.add('$n ${bench.steps[n]}: nobody is in charge');
          }
        }
        check(wrong).isEmpty();
      });
    }
  }
}
