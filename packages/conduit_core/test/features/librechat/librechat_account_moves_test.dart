import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_registry_store.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';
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
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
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
    final held = container.listen(libreChatDatabaseProvider, (_, _) {});
    // Closed for another account, it opens again a turn later.
    while (held.read() == null) {
      await pumpEventQueue();
    }
    return held.read()!;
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

  for (final session in [true, false]) {
    test('is whole at its old address when the move ends as its '
        '${session ? 'session' : 'address'} is saved, and moves with the next '
        'sign-in', () async {
      final container = start();
      final before = await save(container, _http, await signIn(_http));
      await write(container);
      leadsTo = '${_https.baseUrl}/api/auth/login';

      secure.refuses = session
          ? (key) => key.startsWith(SecureLibreChatSessionStore.keyPrefix)
          : (key) => key == LibreChatRegistryStore.key;
      await check(save(container, _https, await signIn(_https)))
          .throws<StateError>();
      secure.refuses = null;

      final next = start();
      check(await saved(next)).deepEquals([(before.id, _http.baseUrl)]);
      check(await next.read(libreChatSessionProvider.future))
          .isA<LibreChatSignedInState>()
          .has((it) => it.account.id, 'account')
          .equals(before.id);
      await checkWritten(next);

      final moved = await save(next, _https, await signIn(_https));
      check(moved.id).equals(before.id);
      check(await saved(next)).deepEquals([(before.id, _https.baseUrl)]);
      await checkWritten(next);
    });
  }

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
  bool Function(String key)? refuses;

  @override
  Future<void> write({required String key, required String? value}) =>
      refuses?.call(key) ?? false
      ? Future.error(StateError('The Keychain refused the write.'))
      : super.write(key: key, value: value);
}
