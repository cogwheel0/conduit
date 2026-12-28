import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_cookies.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_registry_store.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/database_opener.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/providers/storage_providers.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _http = LibreChatServer(baseUrl: 'http://chat.example:3080');
const _https = LibreChatServer(baseUrl: 'https://chat.example:3443');

/// An account saved at an http address whose user signs in at https.
void main() {
  late FakeLibreChatServer fake;
  late _Storage secure;
  late Directory directory;

  /// Where a sign-in at http leads; null while it is answered there.
  String? leadsTo;

  setUp(() async {
    final warns = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    addTearDown(
      () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warns,
    );
    PreferencesStore.installLoader(() async => InMemoryKeyValueStore());
    await PreferencesStore.ensureInitialized();
    addTearDown(PreferencesStore.debugReset);
    directory = await Directory.systemTemp.createTemp('lc-moves');
    addTearDown(() => directory.delete(recursive: true));
    secure = _Storage();
    leadsTo = null;
    fake = FakeLibreChatServer()
      ..addUser()
      ..addUser(email: 'finch@example.com', password: 'finch-word')
      ..on('GET', '/api/auth/login', (request, _) {
        final to = leadsTo;
        return request.uri.isScheme('http') && to != null
            ? FakeLibreChatResponse(301, headers: {'location': to})
            : FakeLibreChatResponse.text('Not Found', statusCode: 404);
      });
  });

  /// The app as it starts, on what is stored.
  ProviderContainer start() {
    final container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(secure),
        libreChatHttpAdapterProvider.overrideWithValue(fake),
        databaseOpenerProvider.overrideWithValue(_Files(directory)),
      ],
      retry: (_, _) => null,
    );
    addTearDown(container.dispose);
    return container;
  }

  Future<LibreChatSession> signIn(
    LibreChatServer at, [
    String email = 'dev@example.com',
    String password = 'devpassword',
  ]) async {
    final auth = LibreChatAuthService(at, adapter: fake);
    addTearDown(auth.close);
    return (await auth.signIn(
      email: email,
      password: password,
    ) as LibreChatSignedIn).session;
  }

  Future<LibreChatAccount> save(
    ProviderContainer container,
    LibreChatServer at,
    LibreChatSession session,
  ) => container
      .read(libreChatAccountsProvider)
      .saveSignedIn(server: at, session: session);

  Future<AppDatabase> database(ProviderContainer container) async {
    await container.read(libreChatSessionProvider.future);
    final opened = Completer<AppDatabase>();
    // Closed for another account, it opens again a turn later.
    container.listen(libreChatDatabaseProvider, (_, db) {
      if (db != null && !opened.isCompleted) opened.complete(db);
    }, fireImmediately: true);
    return opened.future;
  }

  /// A chat with a draft, and a new title that waits to be sent.
  Future<void> write(ProviderContainer container) async {
    final db = await database(container);
    await db
        .into(db.chats)
        .insert(
          ChatsCompanion.insert(
            id: 'c1',
            title: 'Herons',
            createdAt: 1,
            updatedAt: 1,
          ),
        );
    await db.composerDraftsDao.saveDraft(
      scope: 'chat',
      chatId: 'c1',
      content: 'And at low tide?',
      updatedAt: 2,
    );
    await db.chatsDao.updateEnvelopeWithOutbox(
      'c1',
      title: const Value('Herons at low tide'),
      enqueue: true,
    );
  }

  Future<void> checkWritten(ProviderContainer container) async {
    final db = await database(container);
    check((await db.chatsDao.getChat('c1'))?.title)
        .equals('Herons at low tide');
    check((await db.composerDraftsDao.readDraft('chat', 'c1'))?.content)
        .equals('And at low tide?');
    check(await db.select(db.outboxOps).get()).length.equals(1);
  }

  Future<List<(String, String)>> saved(ProviderContainer container) async => [
    for (final account in (await container.read(
      libreChatRegistryProvider.future,
    )).accounts)
      (account.id, account.server.baseUrl),
  ];

  test('moves there with its chats, drafts and what waits, and stays the one '
      'account', () async {
    final container = start();
    final before = await save(container, _http, await signIn(_http));
    await write(container);

    leadsTo = '${_https.baseUrl}/api/auth/login';
    final moved = await save(container, _https, await signIn(_https));
    check(moved.id).equals(before.id);
    check(await saved(container)).deepEquals([(before.id, _https.baseUrl)]);
    await checkWritten(container);

    // Signing in there again finds it, with nothing asked at http.
    fake.requests.clear();
    final again = await save(container, _https, await signIn(_https));
    check(again.id).equals(before.id);
    check(fake.requests.map((request) => request.uri.scheme).toSet())
        .deepEquals({'https'});

    // And so does the app once it starts anew.
    final next = start();
    check(await saved(next)).deepEquals([(before.id, _https.baseUrl)]);
    check(await next.read(libreChatSessionProvider.future))
        .isA<LibreChatSignedInState>();
    await checkWritten(next);
  });

  for (final (why, to, email, password) in [
    ('its server answers at http', null, 'dev@example.com', 'devpassword'),
    (
      'it leads to another https address',
      'https://chat.example:4443/api/auth/login',
      'dev@example.com',
      'devpassword',
    ),
    (
      'another user signs in',
      'https://chat.example:3443/api/auth/login',
      'finch@example.com',
      'finch-word',
    ),
  ]) {
    test('stays where it is when $why', () async {
      final container = start();
      final before = await save(container, _http, await signIn(_http));
      await write(container);

      leadsTo = to;
      final other = await save(
        container,
        _https,
        await signIn(_https, email, password),
      );
      check(other.id).not((it) => it.equals(before.id));
      check(await saved(container))
          .deepEquals([(before.id, _http.baseUrl), (other.id, _https.baseUrl)]);
      await container
          .read(libreChatRegistryProvider.notifier)
          .setActive(before.id);
      await checkWritten(container);
    });
  }

  test('stays where it is when nobody can be asked at http', () async {
    final container = start();
    final before = await save(container, _http, await signIn(_http));
    final session = await signIn(_https);
    fake.onRequest = (request) {
      if (request.uri.isScheme('http')) {
        throw const SocketException('synthetic');
      }
    };
    final other = await save(container, _https, session);
    check(other.id).not((it) => it.equals(before.id));
    check(await saved(container)).length.equals(2);
  });

  /// Where the account of [container] is saved, and the refresh cookie its
  /// session opens with.
  Future<(String, String?)> opened(ProviderContainer container) async {
    final account = (await container.read(
      libreChatRegistryProvider.future,
    )).accounts.single;
    final state = await container.read(libreChatSessionProvider.future);
    return (
      account.server.baseUrl,
      state is LibreChatSignedInState ? _refresh(state.handle.current) : null,
    );
  }

  test('is wholly at one address, with the session given there, wherever the '
      'app ends', () async {
    final container = start();
    final before = await save(container, _http, await signIn(_http));
    await write(container);
    final old = (await opened(container)).$2;
    leadsTo = '${_https.baseUrl}/api/auth/login';
    final session = await signIn(_https);
    final moments = <Map<String, String>>[];
    secure.changed = () async => moments.add(await secure.readAll());
    await save(container, _https, session);
    secure.changed = null;

    final seen = <(String, String?)>{};
    for (final moment in moments) {
      secure = _Storage(moment);
      final next = start();
      seen.add(await opened(next));
      await checkWritten(next);
      // Nothing is left of the other session once the app has started.
      await pumpEventQueue();
      check((await secure.readAll()).keys.where(_isSession))
          .length
          .equals(1);
      // The next sign-in there goes on as the one account.
      final again = await save(next, _https, await signIn(_https));
      check(again.id).equals(before.id);
      check(await saved(next)).deepEquals([(before.id, _https.baseUrl)]);
      await checkWritten(next);
      next.dispose();
    }
    check(seen).deepEquals({
      (_http.baseUrl, old),
      (_https.baseUrl, _refresh(session)),
    });
  });

  for (final (what, key) in [
    ('session', _isSession),
    ('address', (String key) => key == LibreChatRegistryStore.key),
  ]) {
    test('is as it was when its $what can\'t be written, and moves with the '
        'next sign-in', () async {
      final container = start();
      final before = await save(container, _http, await signIn(_http));
      await write(container);
      final was = await opened(container);
      final stored = await secure.readAll();
      leadsTo = '${_https.baseUrl}/api/auth/login';

      secure.refuses = key;
      await check(save(container, _https, await signIn(_https)))
          .throws<StateError>();
      secure.refuses = null;
      check(await secure.readAll()).deepEquals(stored);
      check(await opened(container)).equals(was);
      final next = start();
      check(await opened(next)).equals(was);
      await checkWritten(next);

      check((await save(next, _https, await signIn(_https))).id)
          .equals(before.id);
      check(await saved(next)).deepEquals([(before.id, _https.baseUrl)]);
      await checkWritten(next);
    });
  }

  test('has moved when its address is stored, though the write says it '
      'failed', () async {
    final container = start();
    await save(container, _http, await signIn(_http));
    leadsTo = '${_https.baseUrl}/api/auth/login';
    final session = await signIn(_https);
    secure.lies = (key) => key == LibreChatRegistryStore.key;
    await save(container, _https, session);
    secure.lies = null;
    final there = (_https.baseUrl, _refresh(session));
    check(await opened(container)).equals(there);
    check(await opened(start())).equals(there);
  });

  test('keeps a renewal its session saves while a move that fails is under '
      'way', () async {
    final container = start();
    final before = await save(container, _http, await signIn(_http));
    final handle = container.read(libreChatSessionHandleProvider) ??
        (await container.read(libreChatSessionProvider.future)
                as LibreChatSignedInState)
            .handle;
    leadsTo = '${_https.baseUrl}/api/auth/login';
    final session = await signIn(_https);
    late LibreChatSession renewed;
    secure.changed = () async {
      secure
        ..changed = null
        ..refuses = (key) => key == LibreChatRegistryStore.key;
      renewed = await handle.renewAfterRefusal(handle.current!.accessToken);
    };
    await check(save(container, _https, session)).throws<StateError>();
    check(await secure.read(key: SecureLibreChatSessionStore.keyFor(before.id)))
        .isNotNull()
        .contains(renewed.accessToken);
  });

  test('sends its session nowhere but to the address it was given '
      'at', () async {
    final container = start();
    final session = await signIn(_http);
    await save(container, _http, session);
    final pairs = <(String, String?)>{};
    container.listen(libreChatSessionProvider, (_, next) {
      if (next.asData?.value case LibreChatSignedInState(
        :final account,
        :final handle,
      )) {
        pairs.add((
          account.server.baseUrl,
          _refresh(handle.current),
        ));
      }
    }, fireImmediately: true);
    await container.read(libreChatSessionProvider.future);
    leadsTo = '${_https.baseUrl}/api/auth/login';
    final given = await signIn(_https);
    secure.changed = pumpEventQueue;
    await save(container, _https, given);
    await container.read(libreChatSessionProvider.future);
    check(pairs).deepEquals({
      (_http.baseUrl, _refresh(session)),
      (_https.baseUrl, _refresh(given)),
    });
  });

  test('goes by how its server is reached as the move is written', () async {
    final container = start();
    await save(container, _http, await signIn(_http));
    leadsTo = '${_https.baseUrl}/api/auth/login';
    final session = await signIn(_https);
    secure.changed = () async {
      secure.changed = null;
      await container
          .read(libreChatRegistryProvider.notifier)
          .setRouting(_http.baseUrl, ServerTailscaleRouting.never);
    };
    final moved = await save(container, _https, session);
    check(moved.server.toJson()).deepEquals(
      _https.withRouting(ServerTailscaleRouting.never).toJson(),
    );
  });

  for (final cleared in [true, false]) {
    test('stays when ${cleared ? 'every account is signed out of' : 'the '
              'sign-in is superseded'} once its session is stored', () async {
      final container = start();
      await save(container, _http, await signIn(_http));
      leadsTo = '${_https.baseUrl}/api/auth/login';
      final session = await signIn(_https);
      final store = container.read(libreChatRegistryStoreProvider);
      var current = true;
      Future<void>? clearing;
      secure.changed = () async {
        secure.changed = null;
        if (cleared) {
          clearing = store.blockSessionWrites().then((_) => store.deleteAll());
        } else {
          current = false;
        }
      };
      await check(
        container
            .read(libreChatAccountsProvider)
            .saveSignedIn(
              server: _https,
              session: session,
              stillCurrent: () => current,
            ),
      ).throws<Object>();
      await clearing;
      final stored = await secure.readAll();
      check(stored.keys.where(_isSession)).length.equals(cleared ? 0 : 1);
      check('$stored').not((it) => it.contains(_https.baseUrl));
    });
  }

  test('takes nothing of its sessions along once it is signed out '
      'of', () async {
    final container = start();
    final before = await save(container, _http, await signIn(_http));
    leadsTo = '${_https.baseUrl}/api/auth/login';
    await save(container, _https, await signIn(_https));
    await container.read(libreChatAccountsProvider).signOut(before.id);
    check((await secure.readAll()).keys.where(_isSession)).isEmpty();
  });

  test('a sign-in at the address it left is another account, and one at its '
      'new address finds it', () async {
    final container = start();
    final before = await save(container, _http, await signIn(_http));
    leadsTo = '${_https.baseUrl}/api/auth/login';
    await save(container, _https, await signIn(_https));

    leadsTo = null;
    final other = await save(container, _http, await signIn(_http));
    check(other.id).not((it) => it.equals(before.id));
    final both = [(before.id, _https.baseUrl), (other.id, _http.baseUrl)];
    check(await saved(container)).deepEquals(both);
    check((await save(container, _http, await signIn(_http))).id)
        .equals(other.id);
    check((await save(container, _https, await signIn(_https))).id)
        .equals(before.id);
    check(await saved(container)).deepEquals(both);
  });

  test('stays when its user got an account at the new address while its server '
      'was asked', () async {
    final container = start();
    final before = await save(container, _http, await signIn(_http));
    final (first, second) = (await signIn(_https), await signIn(_https));
    final asked = Completer<void>();
    final answered = Completer<void>();
    fake.beforeAnswer = (request) async {
      if (!request.uri.isScheme('http') || asked.isCompleted) return;
      asked.complete();
      await answered.future;
    };
    final slow = save(container, _https, first);
    await asked.future;
    final other = await save(container, _https, second);
    leadsTo = '${_https.baseUrl}/api/auth/login';
    answered.complete();

    check((await slow).id).equals(other.id);
    check(await saved(container))
        .deepEquals([(before.id, _http.baseUrl), (other.id, _https.baseUrl)]);
  });

  test('keeps how its server is reached, unless another way was '
      'picked for the sign-in', () async {
    const own = LibreChatServer(
      baseUrl: 'http://chat.example:3080',
      customHeaders: {'X-Gate': 'synthetic'},
      allowSelfSignedCertificates: true,
      tailscaleRouting: ServerTailscaleRouting.never,
    );
    for (final (picked, expected) in [
      (null, ServerTailscaleRouting.never),
      (ServerTailscaleRouting.always, ServerTailscaleRouting.always),
      (ServerTailscaleRouting.auto, ServerTailscaleRouting.auto),
    ]) {
      secure = _Storage();
      leadsTo = null;
      final container = start();
      await save(container, own, await signIn(own));
      leadsTo = '${_https.baseUrl}/api/auth/login';
      final moved = await container
          .read(libreChatAccountsProvider)
          .saveSignedIn(
            server: _https.withRouting(picked ?? ServerTailscaleRouting.auto),
            session: await signIn(_https),
            routing: picked,
          );
      check(moved.server.toJson())
          .deepEquals(own.at(_https.baseUrl).withRouting(expected).toJson());
    }
  });

  test('beside one there is already, it is left alone', () async {
    final container = start();
    final first = await save(container, _http, await signIn(_http));
    await write(container);
    final second = await save(container, _https, await signIn(_https));
    leadsTo = '${_https.baseUrl}/api/auth/login';

    final again = await save(container, _https, await signIn(_https));
    check(again.id).equals(second.id);
    check(await saved(container))
        .deepEquals([(first.id, _http.baseUrl), (second.id, _https.baseUrl)]);
    await container
        .read(libreChatRegistryProvider.notifier)
        .setActive(first.id);
    await checkWritten(container);
  });
}

final class _Files implements DatabaseOpenerPort {
  _Files(this.directory);

  final Directory directory;

  @override
  QueryExecutor open(String fileName) =>
      NativeDatabase(File('${directory.path}/$fileName.sqlite'));

  @override
  Future<Directory> databaseDirectory() async => directory;
}

/// Refuses to write the keys that [refuses] names.
final class _Storage extends InMemorySecureKeyValueStore {
  _Storage([super.seed]);

  bool Function(String key)? refuses;

  /// Of these it says so, too, and has written them.
  bool Function(String key)? lies;

  /// After each write and delete.
  Future<void> Function()? changed;

  @override
  Future<void> write({required String key, required String? value}) async {
    if (refuses?.call(key) ?? false) {
      throw StateError('The Keychain refused the write.');
    }
    await super.write(key: key, value: value);
    await changed?.call();
    if (lies?.call(key) ?? false) {
      throw StateError('The Keychain refused the write.');
    }
  }

  @override
  Future<void> delete({required String key}) async {
    await super.delete(key: key);
    await changed?.call();
  }
}

bool _isSession(String key) =>
    key.startsWith(SecureLibreChatSessionStore.keyPrefix);

String? _refresh(LibreChatSession? session) =>
    session?.cookies.value(LibreChatCookies.refreshTokenName);
