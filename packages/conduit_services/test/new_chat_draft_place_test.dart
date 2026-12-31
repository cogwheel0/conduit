import 'dart:async';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/chat_database_repository.dart' show ChatStorageKind;
import 'package:conduit_core/database/daos/sent_words.dart' show SentWords;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/stored_composer_item.dart'
    show StoredComposerModel;
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_gone_drafts.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/shared_chat.dart'
    show kChatWriteAccessMetadataKey;
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// A time limit that is never up.
class _NoLimit implements Timer {
  @override
  bool isActive = true;
  @override
  int get tick => 0;
  @override
  void cancel() => isActive = false;
}

/// The account's storage, [asked] for and on its way until [open] is.
class _Opening extends OpenWebUiAccountStorageIsolation {
  final asked = Completer<void>();
  final open = Completer<void>();
  @override
  void build() {}
  @override
  Future<bool?> opened({required Duration atMost}) async {
    if (!asked.isCompleted) asked.complete();
    await open.future;
    return true;
  }
}

class _Listed extends Models {
  _Listed(this.listed);
  final FutureOr<List<Model>> listed;
  @override
  Future<List<Model>> build() async => listed;
}

/// A server that offers [hidden] beside what it lists, once it answers.
class _Api extends ApiService {
  _Api(WorkerManager workers, this.hidden)
    : super(
        serverConfig: const ServerConfig(
          id: 'marsh',
          name: 'Marsh',
          url: 'https://marsh.example.test',
        ),
        workerManager: workers,
      );

  final List<Model> hidden;
  final answer = Completer<void>();
  var asked = 0;

  @override
  Future<List<Model>> getModels({
    bool includeHidden = false,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    asked++;
    await answer.future;
    return hidden;
  }
}

class _SecretsRead extends HermesSecretsLoading {
  @override
  bool build() => false;
}

class _NoDirectModels extends DirectModelDiscoveryController {
  @override
  Future<DirectModelDiscoveryState> build() async =>
      DirectModelDiscoveryState();
}

String _principal(String name) => '${name * 8}-0000-4000-8000-000000000000';

/// Where new chats of the saved Hermes connection [name] keep their drafts.
String _newHermes(String name) {
  final identity = HermesLocalDocumentTrustStore.connectionIdentity(
    endpointIdentity: HermesConfig.connectionEndpoint(
      'https://$name.example.test',
    )!,
    principalId: _principal(name),
  );
  return 'new:hermes:$identity:';
}

typedef _Ask = Future<Object> Function(DraftsService drafts);

/// The draft of a new chat on a host whose windows each show a model of their
/// own, as the Mac's do.
void main() {
  setUp(
    () => PreferencesStore.debugOverride(
      InMemoryKeyValueStore(<String, Object?>{
        PreferenceKeys.hermesConnections: HermesConnectionsDocument(
          connections: [
            for (final name in ['a', 'b', 'c'])
              HermesConnectionProfile(
                id: _principal(name),
                name: name,
                baseUrl: 'https://$name.example.test',
                documentTrustPrincipalId: _principal(name),
              ),
          ],
        ).encode(),
      }),
    ),
  );
  tearDown(PreferencesStore.debugReset);
  const account = Model(id: 'heron', name: 'Heron');
  final agent = hermesSyntheticModel();
  const marsh = ServerConfig(
    id: 'marsh',
    name: 'Marsh',
    url: 'https://marsh.example.test',
  );

  AppDatabase database() {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    return db;
  }

  /// Signed in to an Open WebUI account whose storage is [accountDb], if any,
  /// with [libreChatDb] a LibreChat account's in charge.
  ({ProviderContainer container, DraftsService drafts}) start({
    AppDatabase? accountDb,
    AppDatabase? deviceDb,
    AppDatabase? libreChatDb,
    bool windowsPickModels = true,
    void Function()? modelsChanged,
    AppDatabase? Function(Ref ref)? storage,
    Object Function(Ref ref)? session,
    User? Function(Ref ref)? user,
    AuthNavigationState Function(Ref ref)? signIn,
    AppDatabase? Function(Ref ref)? libreChatStorage,
    AuthNavigationState Function(Ref ref)? libreChatSignIn,
    LibreChatAccount? Function(Ref ref)? libreChatAccount,
    Future<ServerConfig> Function(Ref ref)? server,
    List<Override> also = const [],
    Timer Function(Duration, void Function())? deadline,
  }) {
    final epoch = Object();
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith(storage ?? (_) => accountDb),
        directLocalDatabaseProvider.overrideWithValue(deviceDb ?? database()),
        libreChatDatabaseProvider.overrideWith(
          libreChatStorage ?? (_) => libreChatDb,
        ),
        libreChatAuthNavigationStateProvider.overrideWith(
          libreChatSignIn ?? (_) => AuthNavigationState.authenticated,
        ),
        activeLibreChatAccountProvider.overrideWith(
          libreChatAccount ?? (_) => null,
        ),
        openWebUiAccountAvailableProvider.overrideWith(
          (ref) =>
              accountDb != null &&
              ref.watch(authNavigationStateProvider) ==
                  AuthNavigationState.authenticated,
        ),
        openWebUiAuthSessionEpochProvider.overrideWith(session ?? (_) => epoch),
        authNavigationStateProvider.overrideWith(
          signIn ??
              (_) => accountDb == null
                  ? AuthNavigationState.needsLogin
                  : AuthNavigationState.authenticated,
        ),
        activeServerProvider.overrideWith(
          (ref) async =>
              accountDb == null ? null : await server?.call(ref) ?? marsh,
        ),
        currentUserProvider2.overrideWith(user ?? (_) => null),
        primaryAccountKindProvider.overrideWithValue(
          libreChatDb == null
              ? PrimaryAccountKind.openWebUi
              : PrimaryAccountKind.libreChat,
        ),
        ...also,
      ],
    );
    addTearDown(container.dispose);
    return (
      container: container,
      drafts: DraftsService(
        container,
        temporary: TemporaryChats(),
        windowsPickModels: windowsPickModels,
        modelsChanged: modelsChanged,
        deadline: deadline ?? (_, _) => _NoLimit(),
      ),
    );
  }

  void select(ProviderContainer container, Model? model) =>
      container.read(selectedModelProvider.notifier).set(model);

  Future<void> kept(
    AppDatabase db,
    String scope,
    String words, {
    int at = 1,
    String? recording,
  }) async {
    if (words.isNotEmpty) {
      await db.composerDraftsDao.saveDraft(
        scope: scope,
        chatId: '',
        content: words,
        updatedAt: at,
      );
    }
    if (recording == null) return;
    await db.composerRecordingsDao.create(
      id: recording,
      scope: scope,
      chatId: '',
      createdAt: at,
    );
    await db.composerRecordingsDao.append(recording, Uint8List(4));
    await db.composerRecordingsDao.append(recording, Uint8List(2));
  }

  Future<String> words(DraftsService drafts, [String? folder]) async =>
      (await drafts.get(DraftRef(folderId: folder))).text;

  Future<List<String>> recordings(DraftsService drafts) async {
    final ComposerDraftContext(:store, :scope) = await drafts.contextFor(
      null,
      null,
    );
    return store!.recordings.savedIds(scope, '');
  }

  test('is the same whatever model is selected as it is saved, read and '
      'cleared', () async {
    final (:container, :drafts) = start(accountDb: database());
    await container.read(activeServerProvider.future);
    for (final (saved, read) in [
      (agent, account),
      (account, agent),
      (agent, null),
    ]) {
      select(container, saved);
      await drafts.save(const DraftSave(text: 'Any herons?'));
      select(container, read);
      check(await words(drafts)).equals('Any herons?');
      await drafts.save(const DraftSave(text: ''));
      select(container, saved);
      check(await words(drafts)).isEmpty();
    }
  });

  test('has what was kept apart for Hermes models, too, each folder its '
      'own', () async {
    final db = database();
    await kept(db, 'new:', 'Any herons?');
    await kept(db, _newHermes('a'), 'Read the log', at: 2, recording: 'r1');
    await kept(db, _newHermes('b'), 'And the tides', at: 3);
    await kept(db, _newHermes('c'), '', recording: 'r2');
    await kept(db, '${_newHermes('a')}garden', 'Water the ferns');
    final (:container, :drafts) = start(accountDb: db);
    await container.read(activeServerProvider.future);

    const all = 'Any herons?\n\nAnd the tides\n\nRead the log';
    // Asked by two windows at once.
    final (first, second) = await (words(drafts), words(drafts)).wait;
    check([first, second]).deepEquals([all, all]);
    check(await recordings(drafts)).unorderedEquals(['r1', 'r2']);
    check(await db.composerRecordingsDao.readPcm('r1')).length.equals(6);
    check(await words(drafts, 'garden')).equals('Water the ferns');

    // Sent: none of it comes back.
    await drafts.save(const DraftSave(text: ''));
    check(await words(drafts)).isEmpty();
    final left = await db.select(db.composerDrafts).get();
    check(left.map((row) => row.scope)).deepEquals(['new:garden']);
  });

  test('has nothing of what another storage keeps, which stays '
      'there', () async {
    final (device, first, second) = (database(), database(), database());
    await kept(device, _newHermes('a'), 'Read the log', recording: 'r1');
    await kept(first, _newHermes('a'), 'And the tides');
    for (final libreChat in [true, false]) {
      final (:container, :drafts) = start(
        accountDb: libreChat ? first : second,
        libreChatDb: libreChat ? second : null,
        deviceDb: device,
      );
      await container.read(activeServerProvider.future);
      check(await words(drafts)).isEmpty();
      check(await recordings(drafts)).isEmpty();
    }
    // Each is there for its own.
    check(await words(start(deviceDb: device).drafts)).equals('Read the log');
    check(await words(start(accountDb: first).drafts)).equals('And the tides');
  });

  test('that cannot be moved stays where it was, and is moved below the new '
      'words once it can be', () async {
    final db = database();
    await kept(db, _newHermes('a'), 'Read the log', recording: 'r1');
    await db.customStatement(
      'CREATE TRIGGER stay BEFORE DELETE ON composer_drafts '
      "BEGIN SELECT RAISE(ABORT, 'stuck'); END",
    );
    final (:container, :drafts) = start(accountDb: db);
    await container.read(activeServerProvider.future);

    check(await words(drafts)).isEmpty();
    check(await recordings(drafts)).isEmpty();
    await drafts.save(const DraftSave(text: 'Any herons?'));
    check(await words(drafts)).equals('Any herons?');

    await db.customStatement('DROP TRIGGER stay');
    check(await words(drafts)).equals('Any herons?\n\nRead the log');
    check(await recordings(drafts)).deepEquals(['r1']);
  });

  test('is read once the sign-in has settled, which is no other '
      'account', () async {
    final db = database();
    await kept(db, 'new:', 'Any herons?');
    AppDatabase? opened;
    var (epoch, signIn) = (Object(), AuthNavigationState.loading);
    final (:container, :drafts) = start(
      accountDb: db,
      storage: (_) => opened,
      session: (_) => epoch,
      signIn: (_) => signIn,
    );
    Draft? read;
    final reading = drafts.get(const DraftRef()).then((draft) => read = draft);
    await pumpEventQueue();
    check(read).isNull();
    // Written before that, words are another account's.
    await check(drafts.save(const DraftSave(text: 'Not for this one')))
        .throws<RpcError>();

    (epoch, signIn) = (Object(), AuthNavigationState.authenticated);
    final signedIn = start(accountDb: db, storage: (_) => null).drafts;
    await check(
      because: 'its storage is not open yet',
      signedIn.get(const DraftRef()),
    ).throws<RpcError>();

    opened = db;
    container
      ..invalidate(appDatabaseProvider)
      ..invalidate(openWebUiAuthSessionEpochProvider)
      ..invalidate(authNavigationStateProvider);
    await reading;
    check(read!.text).equals('Any herons?');
    check(read!.stored).isTrue();
    // What could not be saved then is, now that it is asked for again.
    check((await drafts.save(const DraftSave(text: 'Two herons'))).stored)
        .isTrue();
    check(await words(drafts)).equals('Two herons');
  });

  group('of a chat', () {
    /// Has chat `reeds`, and [words] unsent in it.
    Future<AppDatabase> withReeds(String words) async {
      final db = database();
      await db
          .into(db.chats)
          .insert(
            ChatsCompanion.insert(
              id: 'reeds',
              title: 'Reeds',
              createdAt: 1,
              updatedAt: 1,
            ),
          );
      await db.composerDraftsDao.saveDraft(
        scope: 'chat',
        chatId: 'reeds',
        content: words,
        updatedAt: 1,
      );
      return db;
    }

    /// Chats are read once their storage [isOpen]; those of [owner], another
    /// person, take replies.
    Override chats(bool Function() isOpen, {String? owner}) =>
        loadConversationProvider.overrideWith((_, id) async {
          if (!isOpen()) throw StateError('not open');
          final chat = Conversation(
            id: id,
            title: 'Reeds',
            createdAt: DateTime.utc(2026),
            updatedAt: DateTime.utc(2026),
            userId: owner,
            metadata: {if (owner != null) kChatWriteAccessMetadataKey: true},
          );
          return withChatStorageProvenance(chat, ChatStorageKind.openWebUi);
        });
    const reeds = DraftRef(chatId: 'reeds');

    test('is read once the sign-in has settled, too, and not said to be empty '
        'before', () async {
      final db = await withReeds('Any herons?');
      AppDatabase? opened;
      var signIn = AuthNavigationState.loading;
      final (:container, :drafts) = start(
        accountDb: db,
        storage: (_) => opened,
        signIn: (_) => signIn,
        also: [chats(() => opened != null)],
      );
      Draft? read;
      final reading = drafts.get(reeds).then((draft) => read = draft);
      await pumpEventQueue();
      check(read).isNull();

      (opened, signIn) = (db, AuthNavigationState.authenticated);
      container
        ..invalidate(appDatabaseProvider)
        ..invalidate(authNavigationStateProvider);
      await reading;
      check(read!.text).equals('Any herons?');
      check(read!.stored).isTrue();
    });

    test("is not the next account's that comes into use as the storage "
        'opens', () async {
      final second = await withReeds('Not for the first account');
      var server = Future.value(marsh);
      AppDatabase? opened;
      var epoch = Object();
      final isolation = _Opening();
      final (:container, :drafts) = start(
        accountDb: second,
        server: (_) => server,
        storage: (_) => opened,
        session: (_) => epoch,
        also: [
          isAuthenticatedProvider2.overrideWith((_) => true),
          openWebUiAccountStorageIsolationProvider.overrideWith(
            () => isolation,
          ),
          apiServiceProvider.overrideWithValue(null),
          chats(() => opened != null),
        ],
      );
      container.read(openWebUiAccountStorageIsolationProvider);
      await container.read(activeServerProvider.future);
      final refused = check(drafts.get(reeds)).throws<RpcError>(
        (error) => error
            .has((error) => error.code, 'code')
            .equals(ConduitErrorCodes.sessionExpired),
      );
      await isolation.asked.future;
      server = Future.value(marsh.copyWith(id: 'fen'));
      epoch = Object();
      opened = second;
      container
        ..invalidate(activeServerProvider)
        ..invalidate(openWebUiAuthSessionEpochProvider)
        ..invalidate(appDatabaseProvider);
      await container.read(activeServerProvider.future);
      isolation.open.complete();
      await refused;
      check((await drafts.get(reeds)).text).equals('Not for the first account');
    });

    test('that a link shares is not waited for as the storage opens, nor '
        'read', () async {
      final isolation = _Opening();
      final (:container, :drafts) = start(
        accountDb: database(),
        storage: (_) => null,
        also: [
          isAuthenticatedProvider2.overrideWith((_) => true),
          openWebUiAccountStorageIsolationProvider.overrideWith(
            () => isolation,
          ),
          apiServiceProvider.overrideWithValue(null),
          chats(() => throw StateError('read')),
        ],
      );
      container.read(openWebUiAccountStorageIsolationProvider);
      Draft? read;
      drafts
          .get(const DraftRef(chatId: 'shared:reeds'))
          .then((draft) => read = draft)
          .ignore();
      await pumpEventQueue();
      check(isolation.asked.isCompleted).isFalse();
      check(read).isNotNull().has((it) => it.stored, 'stored').isFalse();
    });

    test('that keeps none with the account is not waited for', () async {
      final db = database();
      var signIn = AuthNavigationState.authenticated;
      AppDatabase? opened = db;
      final (:container, :drafts) = start(
        accountDb: db,
        storage: (_) => opened,
        signIn: (_) => signIn,
        user: (_) => const User(
          id: 'wren',
          username: 'Wren',
          email: 'wren@marsh.example.test',
          role: 'user',
        ),
        also: [chats(() => opened != null, owner: 'robin')],
      );
      // Known to be another person's from here on.
      check((await drafts.get(reeds)).stored).isFalse();
      (opened, signIn) = (null, AuthNavigationState.loading);
      container
        ..invalidate(appDatabaseProvider)
        ..invalidate(authNavigationStateProvider);
      final read = <String>[];
      for (final id in ['reeds', 'shared:reeds']) {
        unawaited(
          drafts.get(DraftRef(chatId: id)).then((draft) {
            check(draft.stored).isFalse();
            read.add(id);
          }),
        );
      }
      await pumpEventQueue();
      check(read).unorderedEquals(['reeds', 'shared:reeds']);
    });
  });

  test('of a LibreChat account is read once its storage is open, and nothing '
      'is said to be saved before', () async {
    final db = database();
    await kept(db, 'new:', 'Any herons?');
    AppDatabase? opened;
    var signIn = AuthNavigationState.loading;
    final (:container, :drafts) = start(
      libreChatDb: db,
      libreChatStorage: (_) => opened,
      libreChatSignIn: (_) => signIn,
    );
    Draft? read;
    final reading = drafts.get(const DraftRef()).then((draft) => read = draft);
    for (final state in [signIn, AuthNavigationState.authenticated]) {
      signIn = state;
      container.invalidate(libreChatAuthNavigationStateProvider);
      await pumpEventQueue();
      check(read).isNull();
      await check(drafts.save(const DraftSave(text: 'Too early')))
          .throws<RpcError>();
    }

    opened = db;
    container.invalidate(libreChatDatabaseProvider);
    await reading;
    check(read!.text).equals('Any herons?');
  });

  for (final (:what, :ask) in <({String what, _Ask ask})>[
    (what: 'read', ask: (drafts) => drafts.get(const DraftRef())),
    // As its recordings are listed, and a new one is given its place.
    (what: 'placed', ask: (drafts) => drafts.contextFor(null, null)),
    (what: 'saved', ask: (drafts) => drafts.save(const DraftSave(text: 'x'))),
    (
      what: "read in the other's chat",
      ask: (drafts) => drafts.get(const DraftRef(chatId: 'c1')),
    ),
  ]) {
    test('of a LibreChat account is not another one\'s that comes into use as '
        'it is $what', () async {
      LibreChatAccount account(String user) => LibreChatAccount(
        id: 'librechat:$user',
        server: const LibreChatServer(baseUrl: 'https://fen.example.test'),
        userId: user,
      );
      final second = database();
      await kept(second, 'new:', 'Not for the first account');
      var (inUse, opened) = (account('ada'), null as AppDatabase?);
      final (:container, :drafts) = start(
        libreChatDb: second,
        libreChatStorage: (_) => opened,
        libreChatAccount: (_) => inUse,
      );
      final asked = ask(drafts);
      (inUse, opened) = (account('bo'), second);
      container
        ..invalidate(activeLibreChatAccountProvider)
        ..invalidate(libreChatDatabaseProvider);

      await check(asked).throws<RpcError>(
        (error) => error
            .has((error) => error.code, 'code')
            .equals(ConduitErrorCodes.sessionExpired),
      );
      final row = (await second.select(second.composerDrafts).get()).single;
      check(row.content).equals('Not for the first account');
      check(await words(drafts)).equals('Not for the first account');

      // Written for the first one, and sent once the other is in use.
      await check(
        drafts.save(const DraftSave(text: 'x', account: 'librechat:ada')),
      ).throws<RpcError>();
      check(await words(drafts)).equals('Not for the first account');
      await drafts.save(const DraftSave(text: 'x', account: 'librechat:bo'));
      check(await words(drafts)).equals('x');
    });
  }

  test("is not another Open WebUI account's that comes into use as the "
      'sign-in is waited for', () async {
    final second = database();
    await kept(second, 'new:', 'Not for the first account');
    var (server, epoch) = (marsh, Object());
    var signIn = AuthNavigationState.loading;
    final (:container, :drafts) = start(
      accountDb: second,
      server: (_) async => server,
      session: (_) => epoch,
      signIn: (_) => signIn,
    );
    await container.read(activeServerProvider.future);
    final refused = check(words(drafts)).throws<RpcError>();
    server = marsh.copyWith(id: 'fen');
    (epoch, signIn) = (Object(), AuthNavigationState.authenticated);
    container.invalidate(activeServerProvider);
    await container.read(activeServerProvider.future);
    container
      ..invalidate(openWebUiAuthSessionEpochProvider)
      ..invalidate(authNavigationStateProvider);
    await refused;
    check(await words(drafts)).equals('Not for the first account');
  });

  test("is not the next account's that is known only after a moment of "
      'none', () async {
    final second = database();
    await kept(second, 'new:', 'Not for the first account');
    var server = Future.value(marsh);
    AppDatabase? opened;
    var (epoch, signIn) = (Object(), AuthNavigationState.loading);
    final isolation = _Opening();
    final (:container, :drafts) = start(
      accountDb: second,
      server: (_) => server,
      storage: (_) => opened,
      session: (_) => epoch,
      signIn: (_) => signIn,
      also: [
        isAuthenticatedProvider2.overrideWith((_) => true),
        openWebUiAccountStorageIsolationProvider.overrideWith(() => isolation),
      ],
    );
    container.read(openWebUiAccountStorageIsolationProvider);
    await container.read(activeServerProvider.future);
    final refused = check(words(drafts)).throws<RpcError>(
      (error) => error
          .has((error) => error.code, 'code')
          .equals(ConduitErrorCodes.sessionExpired),
    );
    // On the way to the other one: its session is there, nobody is known.
    final next = Completer<ServerConfig>();
    server = next.future;
    (epoch, signIn) = (Object(), AuthNavigationState.authenticated);
    container
      ..invalidate(activeServerProvider)
      ..invalidate(openWebUiAuthSessionEpochProvider)
      ..invalidate(authNavigationStateProvider);
    await isolation.asked.future;
    next.complete(marsh.copyWith(id: 'fen'));
    await container.read(activeServerProvider.future);
    opened = second;
    container.invalidate(appDatabaseProvider);
    isolation.open.complete();
    await refused;
    check(await words(drafts)).equals('Not for the first account');
  });

  test('of a LibreChat account signed out of is not waited for', () async {
    final (container: _, :drafts) = start(
      libreChatDb: database(),
      libreChatStorage: (_) => null,
      libreChatSignIn: (_) => AuthNavigationState.needsLogin,
    );
    check((await drafts.get(const DraftRef())).stored).isFalse();
    check((await drafts.save(const DraftSave(text: 'x'))).stored).isFalse();
  });

  test('is not waited for longer than three seconds, and then not said to be '
      'empty', () {
    fakeAsync((time) {
      final (container: _, :drafts) = start(
        deadline: Timer.new,
        accountDb: database(),
        storage: (_) => null,
        signIn: (_) => AuthNavigationState.loading,
      );
      Object? failure;
      unawaited(
        drafts
            .get(const DraftRef())
            .then<void>((_) {}, onError: (Object error) => failure = error),
      );
      time.elapse(const Duration(milliseconds: 2900));
      check(failure).isNull();
      time.elapse(const Duration(milliseconds: 200));
      check(failure)
          .isA<RpcError>()
          .has((error) => error.code, 'code')
          .equals(ConduitErrorCodes.timeout);
    });
  });

  test("takes nothing of another account's that comes into use as it is "
      'moved', () async {
    final (first, second) = (database(), database());
    await kept(first, _newHermes('a'), 'Read the log');
    await kept(second, _newHermes('a'), 'Not for the first account');
    var (opened, epoch) = (first, Object());
    late ProviderContainer container;
    final DraftsService drafts;
    (:container, :drafts) = start(
      accountDb: first,
      storage: (_) => opened,
      session: (_) => epoch,
      // Read as the draft's place is told: the account changes right after.
      user: (_) {
        if (identical(opened, first)) {
          scheduleMicrotask(() {
            (opened, epoch) = (second, Object());
            container
              ..invalidate(appDatabaseProvider)
              ..invalidate(openWebUiAuthSessionEpochProvider);
          });
        }
        return null;
      },
    );
    await container.read(activeServerProvider.future);

    await check(words(drafts)).throws<RpcError>();
    for (final (db, text) in [
      (first, 'Read the log'),
      (second, 'Not for the first account'),
    ]) {
      final row = (await db.select(db.composerDrafts).get()).single;
      check((row.scope, row.content)).equals((_newHermes('a'), text));
    }
    // Asked again, it is the account in use's.
    check(await words(drafts)).equals('Not for the first account');
  });

  test('is held to the account that is known only as its storage '
      'opens', () async {
    final (first, second) = (database(), database());
    await kept(first, _newHermes('a'), 'Read the log');
    await kept(second, _newHermes('a'), 'Not for the first account');
    final before = Completer<ServerConfig>();
    var server = before.future;
    AppDatabase? opened;
    var signIn = AuthNavigationState.loading;
    final isolation = _Opening();
    late ProviderContainer container;
    final DraftsService drafts;
    (:container, :drafts) = start(
      accountDb: first,
      server: (_) => server,
      storage: (_) => opened,
      signIn: (_) => signIn,
      // Read as the draft's place is told: the account changes right after.
      user: (_) {
        if (identical(opened, first)) {
          scheduleMicrotask(() {
            server = Future.value(marsh.copyWith(id: 'fen'));
            opened = second;
            container
              ..invalidate(activeServerProvider)
              ..invalidate(appDatabaseProvider);
          });
        }
        return null;
      },
      also: [
        isAuthenticatedProvider2.overrideWith((_) => true),
        openWebUiAccountStorageIsolationProvider.overrideWith(() => isolation),
      ],
    );
    container.read(openWebUiAccountStorageIsolationProvider);
    final refused = check(words(drafts)).throws<RpcError>(
      (error) => error
          .has((error) => error.code, 'code')
          .equals(ConduitErrorCodes.sessionExpired),
    );
    before.complete(marsh);
    await container.read(activeServerProvider.future);
    // Signed in, and for a moment nobody is known.
    final known = Completer<ServerConfig>();
    server = known.future;
    signIn = AuthNavigationState.authenticated;
    container
      ..invalidate(activeServerProvider)
      ..invalidate(authNavigationStateProvider);
    await isolation.asked.future;
    known.complete(marsh);
    await container.read(activeServerProvider.future);
    opened = first;
    container.invalidate(appDatabaseProvider);
    isolation.open.complete();
    await refused;
    final left = (await second.select(second.composerDrafts).get()).single;
    check(left.content).equals('Not for the first account');
  });

  test('without an account is kept on the device, also when it is asked for '
      'before that is known', () async {
    final device = database();
    await kept(device, _newHermes('a'), 'Read the log');
    final (container: _, :drafts) = start(deviceDb: device);
    check(await words(drafts)).equals('Read the log');
    await drafts.save(const DraftSave(text: 'Any herons?'));
    check(await words(drafts)).equals('Any herons?');
  });

  test("a Hermes chat's words are there in the next run, and a temporary "
      "chat's are not kept", () async {
    final device = database();
    final hermes = [
      hermesActiveConnectionIdProvider.overrideWithValue('shed'),
      hermesConnectionsProvider.overrideWithValue(const [
        HermesConnectionProfile(
          id: 'shed',
          name: 'Shed',
          documentTrustPrincipalId: 'wren',
          baseUrl: 'https://hermes.example.com',
        ),
      ]),
    ];
    DraftsService run() => start(deviceDb: device, also: hermes).drafts;
    const chat = 'local:hermes_s1';
    final saved = await run().save(
      const DraftSave(chatId: chat, text: 'Half a thought'),
    );
    check(saved.stored).isTrue();
    check((await run().get(const DraftRef(chatId: chat))).text)
        .equals('Half a thought');

    final passing = await run().save(
      const DraftSave(chatId: 'local:4f1c', text: 'Not this'),
    );
    check(passing.stored).isFalse();
  });

  group('the model somebody picked for it', () {
    const direct = Model(id: 'direct:shore:a2l0ZXM', name: 'Kites');
    late AppDatabase db;
    late String? hermesOwner;
    setUp(() {
      db = database();
      hermesOwner = 'shed';
    });

    /// A start of the app, whose server lists [listed], once that is known.
    Future<DraftsService> run(
      FutureOr<List<Model>> listed, {
      ApiService? api,
      void Function()? modelsChanged,
      List<Override> also = const [],
    }) async {
      final (:container, :drafts) = start(
        accountDb: db,
        modelsChanged: modelsChanged,
        also: [
          modelsProvider.overrideWith(() => _Listed(listed)),
          hermesDraftOwnerProvider.overrideWithValue(hermesOwner),
          directModelDiscoveryProvider.overrideWith(_NoDirectModels.new),
          apiServiceProvider.overrideWithValue(api),
          ...also,
        ],
      );
      container
        ..listen(modelsProvider, (_, _) {})
        ..listen(directModelDiscoveryProvider, (_, _) {})
        ..listen(hermesDesktopModelsProvider, (_, _) {});
      await container.read(activeServerProvider.future);
      await pumpEventQueue();
      return drafts;
    }

    Future<DraftModelDto?> model(DraftsService drafts) async =>
        (await drafts.get(const DraftRef())).model;

    test('is there after a start, as long as anything is unsent', () async {
      final first = await run([account, agent]);
      await first.save(DraftSave(text: 'Any herons?', model: agent.id));
      check(await model(await run([account, agent]))).equals(
        DraftModelDto(id: agent.id, name: agent.name, state: 'offered'),
      );
      final next = await run([account, agent]);
      await next.save(const DraftSave(text: 'Any herons there?'));
      check((await model(next))?.id).equals(agent.id);
      await next.save(const DraftSave(text: ''));
      check(await model(next)).isNull();
      // Emptied, it is forgotten: the next words are not for it.
      await next.save(const DraftSave(text: 'And terns?'));
      check(await model(next)).isNull();
      await next.save(DraftSave(model: agent.id));
      check((await model(next))?.id).equals(agent.id);
      await next.save(const DraftSave(model: ''));
      check(await model(next)).isNull();
      // Picked before the first word, it is there whoever reads the draft; and
      // with the words it goes.
      await next.save(const DraftSave(text: ''));
      await next.save(DraftSave(model: agent.id));
      check(await model(next)).isNull();
      await next.save(const DraftSave(text: 'Any egrets?'));
      check((await model(next))?.id).equals(agent.id);
      await next.save(const DraftSave(text: ''));
      await next.save(const DraftSave(text: 'Or storks?'));
      check(await model(next)).isNull();
    });

    test('stays the connection\'s it was picked from as its words are typed on, '
        'though another one has that id', () async {
      hermesOwner = 'fen';
      final drafts = await run([account, agent]);
      await drafts.save(DraftSave(text: 'Any herons?', model: agent.id));
      check((await model(drafts))?.state).equals('offered');
      hermesOwner = 'marsh';
      final elsewhere = await run([account, agent]);
      check((await model(elsewhere))?.state).equals('gone');
      await elsewhere.save(
        DraftSave(text: 'Any herons there?', model: agent.id),
      );
      check((await model(elsewhere))?.state).equals('gone');
      // Picked there, it is that one's.
      await elsewhere.save(DraftSave(model: agent.id));
      check((await model(elsewhere))?.state).equals('offered');
      check((await elsewhere.get(const DraftRef())).text)
          .equals('Any herons there?');
    });

    // Quick Ask's words for a model of this computer, while New Chat's draft is
    // for the server's.
    test('is not that of a message from another box', () async {
      const onDevice = Model(id: 'direct:apple-on-device:eA', name: 'Here');
      const sent = SendTurn(text: 'Only here', model: 'direct:apple-on-device:eA');
      for (final (written, expected) in [('', onDevice.id), ('Any herons?', '')]) {
        db = database();
        final first = await run([account, agent, onDevice]);
        await first.save(DraftSave(text: written, model: account.id));
        await first.keepSent(sent);
        final next = await run([account, agent, onDevice]);
        final draft = await next.get(const DraftRef());
        check(draft.text).endsWith('Only here');
        check(draft.model?.id).equals(expected);
      }
    });

    // It waited in a chat that was never stored as the app ended. What is written
    // before New Chat is read again meets it there.
    test('comes with a message that waited, and stays as its words are typed on',
        () async {
      for (final (written, expected) in [
        (null, agent.id),
        (agent, agent.id),
        (account, ''),
      ]) {
        db = database();
        final first = await run([account, agent]);
        if (written != null) {
          await first.save(DraftSave(text: 'Any herons?', model: written.id));
        }
        final box = await first.contextFor(null, null);
        await box.store!.waiting(
          '00000000-0000-4000-8000-000000000001',
          'chat',
          'never-stored',
          const SentWords('And storks?', plain: true),
          const [],
          model: const StoredComposerModel(
            id: kHermesDefaultModelId,
            name: 'Hermes',
            service: 'hermes',
            hermesOwner: 'shed',
          ),
        );
        final next = await run([account, agent]);
        final draft = await next.get(const DraftRef());
        check(draft.text).endsWith('And storks?');
        check(draft.model?.id).equals(expected);
        if (expected.isEmpty) continue;
        final more = '${draft.text} And terns?';
        await next.save(
          DraftSave(text: more, model: expected, returned: draft.returned),
        );
        final again = await (await run([account, agent])).get(const DraftRef());
        check((again.text, again.model?.id)).equals((more, expected));
      }
    });

    test('is looked for while its Hermes gateway can\'t be read', () async {
      final pricier = hermesDesktopModel(
        modelId: 'pricier',
        name: 'Pricier',
        provider: 'synthetic',
      );
      await (await run([account, pricier])).save(
        DraftSave(text: 'Any herons?', model: pricier.id),
      );
      for (final (read, state) in [
        (() async => throw StateError('No answer.'), 'looking'),
        (() async => const <Model>[], 'gone'),
      ]) {
        final drafts = await run(
          [account],
          also: [
            hermesDesktopModelsProvider.overrideWith((ref) => read()),
            hermesSecretsLoadingProvider.overrideWith(_SecretsRead.new),
          ],
        );
        await pumpEventQueue();
        check((await model(drafts))?.state).equals(state);
      }
    });

    test('one the list leaves out is asked for once, and the windows hear of the '
        'answer', () async {
      final workers = WorkerManager();
      addTearDown(workers.dispose);
      await (await run([account])).save(
        DraftSave(text: 'Any herons?', model: account.id),
      );
      for (final (hidden, answer) in [(true, 'offered'), (false, 'gone')]) {
        final api = _Api(workers, [if (hidden) account]);
        addTearDown(api.dispose);
        var heard = 0;
        final drafts = await run([agent], api: api, modelsChanged: () => heard++);
        check((await model(drafts))?.state).equals('looking');
        check((await model(drafts))?.state).equals('looking');
        api.answer.complete();
        await pumpEventQueue();
        check((api.asked, heard)).equals((1, 1));
        check((await model(drafts))?.state).equals(answer);
        check(api.asked).equals(1);
      }
    });

    test('is never another of its id', () async {
      final first = await run([account, agent]);
      Future<String?> state(FutureOr<List<Model>> listed) async =>
          (await model(await run(listed)))?.state;

      await first.save(DraftSave(text: 'Any herons?', model: agent.id));
      hermesOwner = 'pier';
      check(because: 'another Hermes', await state([account, agent]))
          .equals('gone');

      await first.save(DraftSave(model: direct.id));
      check(because: "a server's of that id", await state([account, direct]))
          .equals('gone');

      await first.save(DraftSave(model: account.id));
      check(await state([agent])).equals('gone');
      check(await state([account])).equals('offered');
      check(because: 'still on its way', await state(Completer<List<Model>>().future))
          .equals('looking');
    });
  });

  test("stays where the app's own message box keeps it, on a host that shows "
      'that', () async {
    final db = database();
    await kept(db, _newHermes('a'), 'Read the log');
    final (:container, :drafts) = start(
      accountDb: db,
      windowsPickModels: false,
    );
    await container.read(activeServerProvider.future);
    select(container, account);
    check(await words(drafts)).isEmpty();
    final left = await db.select(db.composerDrafts).get();
    check(left.map((row) => row.scope)).deepEquals([_newHermes('a')]);
  });
}
