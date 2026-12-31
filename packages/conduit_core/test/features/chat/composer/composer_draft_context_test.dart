import 'dart:async';
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show activeLibreChatAccountProvider, libreChatDatabaseProvider;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/shared_chat.dart'
    show kChatWriteAccessMetadataKey;
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

class _Input implements ComposerDraftInput {
  String text = '';
  void Function()? _listener;

  @override
  void addListener(void Function() listener) => _listener = listener;
  @override
  void removeListener(void Function() listener) => _listener = null;
  @override
  void replacePlainText(String value) {
    text = value;
    _listener?.call();
  }

  @override
  String snapshotDraft() => text;
  @override
  bool restoreDraft(String snapshot) {
    replacePlainText(snapshot);
    return true;
  }
}

String snapshot(String text) =>
    text.isEmpty ? '' : jsonEncode({'v': 1, 'text': text, 'mentions': const []});

/// Keeps its draft in the form the app's message box does.
class _DraftInput extends _Input {
  @override
  String snapshotDraft() => snapshot(text);

  @override
  bool restoreDraft(String snapshot) {
    if (snapshot.isEmpty) return super.restoreDraft('');
    if (jsonDecode(snapshot) case {'v': 1, 'text': final String text}) {
      return super.restoreDraft(text);
    }
    return false;
  }
}

class _SlowStore extends ComposerDraftStore {
  _SlowStore(super.database);
  final gate = Completer<void>();

  @override
  Future<String?> read(String scope, String chatId) async {
    await gate.future;
    return super.read(scope, chatId);
  }
}

/// Everything waits for [gate], in the order it was asked for.
class _HeldStore extends ComposerDraftStore {
  _HeldStore(super.database);
  final gate = Completer<void>();

  @override
  Future<String?> read(String scope, String chatId) async {
    await gate.future;
    return super.read(scope, chatId);
  }

  @override
  Future<void> saveOver(
    String scope,
    String chatId,
    String Function(String row) content, {
    Set<String> instead = const {},
  }) async {
    await gate.future;
    await super.saveOver(scope, chatId, content, instead: instead);
  }

  @override
  Future<void> clearIfUnchanged(
    String scope,
    String chatId,
    String content,
  ) async {
    await gate.future;
    await super.clearIfUnchanged(scope, chatId, content);
  }
}

/// Where a stored chat's composer draft lives: the database that holds the
/// chat, which the draft's save checks.
void main() {
  late AppDatabase server;
  late AppDatabase local;
  late AppDatabase libreChat;
  late ProviderContainer container;
  late String libreChatUser;
  late DirectModelRegistry models;
  late Model direct;

  setUp(() {
    server = AppDatabase(NativeDatabase.memory());
    local = AppDatabase(NativeDatabase.memory());
    libreChat = AppDatabase(NativeDatabase.memory());
    libreChatUser = 'wren';
    models = DirectModelRegistry();
    direct = models.replaceProfileModels(
      DirectConnectionProfile(
        id: 'shed',
        name: 'Shed',
        adapterKey: 'openai-compatible',
        baseUrl: 'https://models.example.com/v1',
      ),
      [DirectRemoteModel(id: 'finch')],
    ).single;
    container = ProviderContainer(
      overrides: [
        activeServerProvider.overrideWith((ref) async => null),
        currentUserProvider2.overrideWithValue(null),
        appDatabaseProvider.overrideWith((ref) => server),
        directLocalDatabaseProvider.overrideWithValue(local),
        libreChatDatabaseProvider.overrideWithValue(libreChat),
        directModelRegistryProvider.overrideWithValue(models),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.libreChat,
        ),
        activeLibreChatAccountProvider.overrideWith(
          (ref) => LibreChatAccount(
            id: LibreChatAccount.idFor(
              'https://chat.example.com',
              libreChatUser,
            ),
            server: const LibreChatServer(baseUrl: 'https://chat.example.com'),
            userId: libreChatUser,
          ),
        ),
      ],
    );
  });
  tearDown(() async {
    container.dispose();
    await server.close();
    await local.close();
    await libreChat.close();
  });

  Future<void> store(AppDatabase database, String id) =>
      database.chatsDao.upsertServerChat(
        rows: ChatRows(
          chat: ChatRowData(id: id, title: 'Example', createdAt: 1, updatedAt: 1),
          blobHadTitle: true,
          blobHadHistory: false,
        ),
      );

  Conversation chat(String id, ChatStorageKind storage) =>
      withChatStorageProvenance(
        Conversation(
          id: id,
          title: 'Example',
          createdAt: DateTime.utc(2026),
          updatedAt: DateTime.utc(2026),
        ),
        storage,
      );

  test('a stored LibreChat chat keeps its draft in its account\'s database, '
      'where the chat is', () async {
    await store(libreChat, 'harbour');
    final context = resolveComposerDraftContext(
      container.read,
      active: chat('harbour', ChatStorageKind.libreChat),
      selected: null,
      pendingFolderId: null,
      temporaryEnabled: false,
    );
    expect(context.scope, 'chat');

    await context.store!.save(context.scope, 'harbour', 'Pack the kite.');

    expect(
      await ComposerDraftStore(libreChat).read('chat', 'harbour'),
      'Pack the kite.',
    );
    expect(await ComposerDraftStore(local).read('chat', 'harbour'), isNull);
  });

  test('words in another person\'s chat are stored nowhere, and are not the '
      'next account\'s on that server', () async {
    ComposerDraftContext boxOf(String id) {
      final signedIn = ProviderContainer(
        overrides: [
          activeServerProvider.overrideWith((ref) async => null),
          currentUserProvider2.overrideWithValue(
            User(
              id: id,
              username: id,
              email: '$id@example.com',
              role: 'user',
            ),
          ),
          appDatabaseProvider.overrideWith((ref) => server),
          primaryAccountKindProvider.overrideWithValue(
            PrimaryAccountKind.openWebUi,
          ),
        ],
      );
      addTearDown(signedIn.dispose);
      return resolveComposerDraftContext(
        signedIn.read,
        active: chat('herons', ChatStorageKind.openWebUi).copyWith(
          userId: 'wren',
          metadata: const {kChatWriteAccessMetadataKey: true},
        ),
        selected: null,
        pendingFolderId: null,
        temporaryEnabled: false,
      );
    }

    final ada = boxOf('ada');
    expect(ada.store, isNull);
    final input = _Input();
    final binding = ComposerDraftBinding(
      input,
      onFailure: (_, _) => fail('Nothing is read or stored.'),
    );
    addTearDown(binding.dispose);
    await binding.bind(ada);
    input.replacePlainText('And storks?');
    await binding.bind(boxOf('blake'));
    expect(input.text, isEmpty);
    await binding.bind(ada);
    expect(input.text, 'And storks?');
  });

  test('a stored chat its server has not made yet keeps its draft; a temporary '
      'chat, whose id looks the same, does not', () {
    const id = 'local:0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10';
    ComposerDraftContext draftOf(Conversation active) =>
        resolveComposerDraftContext(
          container.read,
          active: active,
          selected: null,
          pendingFolderId: null,
          temporaryEnabled: false,
        );
    final stored = chat(id, ChatStorageKind.openWebUi);

    expect(draftOf(stored).store, isNotNull);
    expect(draftOf(stored.copyWith(metadata: const {})).store, isNull);
  });

  ComposerDraftContext newChat(Model? selected) => resolveComposerDraftContext(
    container.read,
    active: null,
    selected: selected,
    pendingFolderId: null,
    temporaryEnabled: false,
  );

  ComposerDraftContext newLibreChatChat() => newChat(
    libreChatCatalog(
      startupConfig: const {},
      endpoints: const {
        'Ollama': {'type': 'custom'},
      },
      models: const {
        'Ollama': ['llama3.2'],
      },
    ).single,
  );

  test('a new LibreChat chat keeps its draft in the account\'s database',
      () async {
    final context = newLibreChatChat();

    expect(context.store, isNotNull);
    await context.store!.save(context.scope, context.chatId, 'Pack the kite.');

    expect(
      await ComposerDraftStore(libreChat).read(context.scope, ''),
      'Pack the kite.',
    );
    expect(await ComposerDraftStore(server).read(context.scope, ''), isNull);
  });

  test('two LibreChat accounts never share a new chat\'s draft', () {
    final first = newLibreChatChat();
    libreChatUser = 'heron';
    container.invalidate(activeLibreChatAccountProvider);

    expect(composerDraftKey(newLibreChatChat()), isNot(composerDraftKey(first)));
  });

  test('a LibreChat account not known yet is not the device with no account',
      () {
    String owner(PrimaryAccountKind kind) {
      final starting = ProviderContainer(
        overrides: [
          activeServerProvider.overrideWith((ref) async => null),
          currentUserProvider2.overrideWithValue(null),
          appDatabaseProvider.overrideWith((ref) => server),
          libreChatDatabaseProvider.overrideWithValue(null),
          primaryAccountKindProvider.overrideWithValue(kind),
          activeLibreChatAccountProvider.overrideWithValue(null),
        ],
      );
      addTearDown(starting.dispose);
      return resolveComposerDraftContext(
        starting.read,
        active: null,
        selected: null,
        pendingFolderId: null,
        temporaryEnabled: false,
      ).owner.account;
    }

    expect(
      owner(PrimaryAccountKind.libreChat),
      isNot(owner(PrimaryAccountKind.openWebUi)),
    );
  });

  test('a new chat\'s draft from before the database was open finds its place '
      'once it is, and no other draft does', () {
    AppDatabase? opened;
    final starting = ProviderContainer(
      overrides: [
        activeServerProvider.overrideWith((ref) async => null),
        currentUserProvider2.overrideWithValue(null),
        appDatabaseProvider.overrideWith((ref) => opened),
        openWebUiAccountAvailableProvider.overrideWithValue(true),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
      ],
    );
    addTearDown(starting.dispose);
    final draft = resolveComposerDraftContext(
      starting.read,
      active: null,
      selected: null,
      pendingFolderId: 'trips',
      temporaryEnabled: false,
    );
    expect(draft.store, isNull);
    expect(newChatDraftStore(starting.read, draft), isNull);

    opened = server;
    starting.invalidate(appDatabaseProvider);
    expect(newChatDraftStore(starting.read, draft), isNotNull);

    ComposerDraftContext other({
      String account = 'local',
      String chatId = '',
      bool temporary = false,
    }) => (
      owner: (
        backend: draft.owner.backend,
        account: account,
        principal: draft.owner.principal,
        session: draft.owner.session,
      ),
      scope: draft.scope,
      chatId: chatId,
      store: null,
      temporary: temporary,
    );
    expect(newChatDraftStore(starting.read, other()), isNotNull);
    for (final draft in [
      other(account: 'another'),
      other(chatId: 'harbour'),
      other(temporary: true),
    ]) {
      expect(newChatDraftStore(starting.read, draft), isNull);
    }
  });

  test('a Hermes session\'s draft is kept with its connection, and a temporary '
      'chat\'s is not', () async {
    var connection = 'shed';
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(null),
        directLocalDatabaseProvider.overrideWithValue(local),
        currentUserProvider2.overrideWithValue(null),
        hermesActiveConnectionIdProvider.overrideWith((_) => connection),
        hermesConnectionsProvider.overrideWithValue([
          for (final id in ['shed', 'quay'])
            HermesConnectionProfile(
              id: id,
              name: id,
              documentTrustPrincipalId: 'wren-$id',
              baseUrl: 'https://$id.example.com',
            ),
        ]),
      ],
    );
    addTearDown(container.dispose);
    ComposerDraftContext draftOf(String id) => resolveComposerDraftContext(
      container.read,
      active: markNativeHermesConversation(
        Conversation(
          id: id,
          title: 'Shed',
          createdAt: DateTime.utc(2026),
          updatedAt: DateTime.utc(2026),
        ),
      ),
      selected: null,
      pendingFolderId: null,
      temporaryEnabled: false,
    );

    final shed = draftOf('local:hermes_s1');
    expect(shed.temporary, isFalse);
    await shed.store!.save(shed.scope, shed.chatId, 'Half a thought');
    final again = draftOf('local:hermes_s1');
    expect(
      await again.store!.read(again.scope, again.chatId),
      'Half a thought',
    );
    connection = 'quay';
    container.invalidate(hermesActiveConnectionIdProvider);
    final quay = draftOf('local:hermes_s1');
    expect(await quay.store!.read(quay.scope, quay.chatId), isNull);

    final passing = draftOf('local:4f1c');
    expect(passing.temporary, isTrue);
    expect(passing.store, isNull);
  });

  group('a new chat\'s draft left before its storage was open', () {
    late AppDatabase? opened;
    late bool account;
    late Model? picked;
    late Completer<ServerConfig?> accounts;
    late ProviderContainer starting;
    late _DraftInput input;
    late ComposerDraftBinding binding;

    setUp(() {
      opened = null;
      account = true;
      picked = null;
      accounts = Completer()..complete(null);
      starting = ProviderContainer(
        overrides: [
          activeServerProvider.overrideWith((ref) => accounts.future),
          currentUserProvider2.overrideWithValue(null),
          appDatabaseProvider.overrideWith((ref) => opened),
          selectedModelProvider.overrideWithBuild((_, _) => picked),
          directModelRegistryProvider.overrideWithValue(models),
          directModelDiscoveryProvider.overrideWithBuild(
            (_, _) async => DirectModelDiscoveryState(models: const []),
          ),
          authNavigationStateProvider.overrideWithValue(
            AuthNavigationState.needsLogin,
          ),
          libreChatDatabaseProvider.overrideWithValue(null),
          directLocalDatabaseProvider.overrideWithValue(local),
          openWebUiAccountAvailableProvider.overrideWith((ref) => account),
          primaryAccountKindProvider.overrideWithValue(
            PrimaryAccountKind.openWebUi,
          ),
          hermesActiveConnectionIdProvider.overrideWithValue('shed'),
          hermesConnectionsProvider.overrideWithValue(const [
            HermesConnectionProfile(
              id: 'shed',
              name: 'Shed',
              documentTrustPrincipalId: 'wren',
              baseUrl: 'https://hermes.example.com',
            ),
          ]),
        ],
      );
      addTearDown(starting.dispose);
      input = _DraftInput();
      binding = ComposerDraftBinding(
        input,
        onFailure: (_, _) => fail('No'),
        storeOf: (draft) => newChatDraftStore(starting.read, draft),
      );
      addTearDown(binding.dispose);
      starting.listen(newChatDraftStoresProvider, (_, _) => binding.saveLeft());
    });

    ComposerDraftContext newChat({bool hermes = false, bool temporary = false}) =>
        resolveComposerDraftContext(
          starting.read,
          active: null,
          selected: hermes ? hermesSyntheticModel() : null,
          pendingFolderId: null,
          temporaryEnabled: temporary,
        );

    Future<String?> savedIn(AppDatabase database, String scope) async {
      await starting.pump();
      await binding.flush();
      // The left draft's own write, which the flush does not wait for.
      await pumpEventQueue();
      return ComposerDraftStore(database).read(scope, '');
    }

    for (final hermes in [false, true]) {
      for (final temporary in [false, true]) {
        test('is saved once it is: ${hermes ? 'a Hermes' : 'an account\'s'} one, '
            'with ${temporary
                ? 'a temporary chat'
                : hermes
                ? 'the account\'s new chat'
                : 'a new Hermes chat'} on screen', () async {
          await starting.read(activeServerProvider.future);
          final left = newChat(hermes: hermes);
          expect(left.store, isNull);
          await binding.bind(left);
          input.replacePlainText('Pack the kite.');
          picked = hermes ? null : hermesSyntheticModel();
          starting.invalidate(selectedModelProvider);
          await binding.bind(newChat(hermes: !hermes, temporary: temporary));

          opened = server;
          starting.invalidate(appDatabaseProvider);
          expect(await savedIn(server, left.scope), snapshot('Pack the kite.'));
        });
      }
    }

    test('goes to the device only once it is known that no account is there',
        () async {
      account = false;
      accounts = Completer();
      starting
        ..invalidate(openWebUiAccountAvailableProvider)
        ..invalidate(activeServerProvider);
      final left = (
        owner: newChat(hermes: true).owner,
        scope: newChat(hermes: true).scope,
        chatId: '',
        store: null,
        temporary: false,
      );
      await binding.bind(left);
      input.replacePlainText('Pack the kite.');
      await binding.bind(newChat(temporary: true));
      expect(await savedIn(local, left.scope), isNull);

      accounts.complete(null);
      await starting.read(activeServerProvider.future);
      expect(await savedIn(local, left.scope), snapshot('Pack the kite.'));
    });

    test('of an account signed out of goes to the device once a model of this '
        'device is picked, whatever is on screen', () async {
      account = false;
      accounts = Completer()
        ..complete(
          const ServerConfig(
            id: 'home',
            name: 'Home',
            url: 'https://chat.example.com',
          ),
        );
      starting
        ..invalidate(openWebUiAccountAvailableProvider)
        ..invalidate(activeServerProvider);
      await starting.read(activeServerProvider.future);
      final left = newChat();
      await binding.bind(left);
      input.replacePlainText('Pack the kite.');
      await binding.bind(newChat(hermes: true, temporary: true));
      expect(await savedIn(local, left.scope), isNull);

      picked = direct;
      starting.invalidate(selectedModelProvider);
      expect(await savedIn(local, left.scope), snapshot('Pack the kite.'));
    });

    test('waits while another account or Hermes connection is there', () async {
      await starting.read(activeServerProvider.future);
      opened = server;
      starting.invalidate(appDatabaseProvider);
      for (final hermes in [false, true]) {
        final here = newChat(hermes: hermes);
        for (final owner in [
          (
            backend: here.owner.backend,
            account: 'another',
            principal: here.owner.principal,
            session: here.owner.session,
          ),
          (
            backend: here.owner.backend,
            account: here.owner.account,
            principal: 'another',
            session: here.owner.session,
          ),
        ]) {
          expect(
            newChatDraftStore(starting.read, (
              owner: owner,
              scope: here.scope,
              chatId: '',
              store: null,
              temporary: false,
            )),
            isNull,
          );
        }
      }
    });
  });

  test('beside a LibreChat account, a new chat\'s draft is the account\'s with a '
      'model of this device picked, and with none', () {
    final account = newLibreChatChat();

    expect(newChat(direct), account);
    expect(newChat(null), account);
  });

  test('a message sent with a model of this device clears the account\'s draft, '
      'and its chat keeps its own on the device', () async {
    final input = _Input();
    final binding = ComposerDraftBinding(input, onFailure: (_, _) => fail('No'));
    addTearDown(binding.dispose);
    final origin = newChat(direct);
    await binding.bind(origin);
    input.replacePlainText('Pack the kite.');
    await binding.flush();
    expect(
      await ComposerDraftStore(libreChat).read('new:', ''),
      'Pack the kite.',
    );

    await store(local, 'direct-local:kites');
    final sent = resolveComposerDraftContext(
      container.read,
      active: chat('direct-local:kites', ChatStorageKind.directLocal),
      selected: direct,
      pendingFolderId: null,
      temporaryEnabled: false,
    );
    await binding.bind(sent, preserveInput: true);
    await binding.markSent(origin, 'Pack the kite.');
    input.replacePlainText('And the string?');
    await binding.flush();

    expect(await ComposerDraftStore(libreChat).read('new:', ''), isNull);
    expect(await ComposerDraftStore(local).read('new:', ''), isNull);
    expect(
      await ComposerDraftStore(local).read('chat', 'direct-local:kites'),
      'And the string?',
    );
  });

  group('a text the app puts in', () {
    late ComposerDraftStore drafts;
    late _DraftInput input;
    late ComposerDraftBinding binding;

    ComposerDraftContext at(String scope, String id) => (
      owner: (backend: 'account', account: 'a', principal: 'p', session: null),
      scope: scope,
      chatId: id,
      store: drafts,
      temporary: false,
    );
    ComposerDraftContext newChat() => at('new:', '');
    ComposerDraftContext temporary() => (
      owner: newChat().owner,
      scope: 'new:',
      chatId: '',
      store: null,
      temporary: true,
    );

    /// The box as the app has it after a restart: nothing but the rows.
    Future<void> restart() async {
      await binding.dispose();
      input = _DraftInput();
      binding = ComposerDraftBinding(
        input,
        onFailure: (_, _) => fail('No'),
      );
      await binding.bind(newChat());
    }

    Future<void> empty() async {
      input.replacePlainText('');
      await pumpEventQueue();
    }

    /// Sends what the box holds from [origin], as the message box does.
    Future<void> send(ComposerDraftContext origin, String text) async {
      expect(input.text, text);
      final sent = input.snapshotDraft();
      expect(sent, snapshot(text));
      await binding.bind(at('chat', 'made'), preserveInput: true);
      await binding.markSent(origin, sent);
      await empty();
    }

    setUp(() async {
      drafts = ComposerDraftStore(server);
      input = _DraftInput();
      binding = ComposerDraftBinding(input, onFailure: (_, _) => fail('No'));
      for (final id in ['made', 'other']) {
        await store(server, id);
      }
    });
    tearDown(() => binding.dispose());

    for (final draft in ['saved', 'just typed', 'saved and still loading']) {
      for (final (then, shown) in [
        ('stays', 'Shared'),
        ('is sent at once', 'My draft'),
        ('is emptied', 'My draft'),
        ('is left', 'Shared'),
        ('is edited and left', 'Shared, and more'),
      ]) {
        test('over a draft $draft, when it $then', () async {
          if (draft != 'just typed') {
            await drafts.save('new:', '', snapshot('My draft'));
          }
          final bound = binding.bind(newChat());
          if (draft != 'saved and still loading') await bound;
          if (draft == 'just typed') input.replacePlainText('My draft');
          await binding.applyPrefill(newChat(), 'Shared');
          expect(input.text, 'Shared');
          switch (then) {
            case 'is sent at once':
              await send(newChat(), 'Shared');
              expect(input.text, isEmpty, reason: 'the created chat');
              await binding.bind(newChat());
            case 'is emptied':
              await empty();
            case 'is left' || 'is edited and left':
              if (then != 'is left') input.replacePlainText(shown);
              await binding.bind(at('chat', 'other'));
              expect(input.text, isEmpty);
              await binding.bind(newChat());
          }
          expect(input.text, shown);
          await restart();
          expect(input.text, shown);
          if (shown != 'My draft') await empty();
          expect(input.text, 'My draft');
          await empty();
          expect(await drafts.read('new:', ''), isNull);
        });
      }
    }

    test('is sent from a box that is closed meanwhile', () async {
      await drafts.save('new:', '', snapshot('My draft'));
      await binding.bind(newChat());
      await binding.applyPrefill(newChat(), 'Shared');
      final sent = input.snapshotDraft();
      await binding.dispose();
      await binding.markSent(newChat(), sent);
      expect(await drafts.read('new:', ''), snapshot('My draft'));
    });

    test('is dictated on, here and from another chat, over the draft', () async {
      await drafts.save('new:', '', snapshot('My draft'));
      await binding.bind(newChat());
      await binding.applyPrefill(newChat(), 'Shared');
      Future<bool> say(String before, String after) => binding.applyDictation(
        newChat(),
        snapshot(before),
        snapshot(after),
      );
      expect(await say('Shared', 'Shared one'), isTrue);
      await binding.bind(at('chat', 'other'));
      expect(await say('Shared one', 'Shared one two'), isTrue);
      await restart();
      expect(input.text, 'Shared one two');
      await empty();
      expect(input.text, 'My draft');
    });

    // What lies under a shared text, and what becomes of that.
    for (final (covers, draft, recorded) in [
      ('a draft', 'My draft', false),
      ('a recording', '', true),
      ('a draft and its recording', 'My draft', true),
      ('nothing', '', false),
    ]) {
      for (final then in [
        'is sent',
        'is refused',
        'is sent from the native page',
        'is emptied by hand',
        'gives way to another',
        'is there after a restart',
      ]) {
        test('over $covers takes only its own recording along when it '
            '$then', () async {
          var now = DateTime(2026, 3, 14);
          await withClock(Clock(() => now), () async {
            Future<void> record(String id) => server.composerRecordingsDao
                .create(
                  id: id,
                  scope: 'new:',
                  chatId: '',
                  createdAt: now.millisecondsSinceEpoch,
                );
            Future<List<String>> goesAlong() => drafts.recordings.savedIds(
              'new:',
              '',
              after: binding.takesRecordingsAfter(newChat()),
            );
            void later() => now = now.add(const Duration(seconds: 1));
            final all = [if (recorded) 'old', 'new'];

            if (draft.isNotEmpty) await drafts.save('new:', '', snapshot(draft));
            if (recorded) await record('old');
            await binding.bind(newChat());
            later();
            await binding.applyPrefill(newChat(), 'Shared');
            later();
            await record('new');
            later();
            expect(await goesAlong(), ['new']);
            switch (then) {
              case 'is sent':
                await send(newChat(), 'Shared');
                await binding.bind(newChat());
              case 'is refused':
                binding.emptyFor(1);
                await pumpEventQueue();
                expect(input.text, isEmpty);
                input.replacePlainText('Shared');
                await pumpEventQueue();
                expect(await goesAlong(), ['new']);
                await empty();
              case 'is sent from the native page':
                binding.emptyFor(1);
                await pumpEventQueue();
                binding.sendTaken(2);
                expect(input.text, isEmpty);
                binding.sendTaken(1);
              case 'is emptied by hand':
                await empty();
              case 'gives way to another':
                await binding.applyPrefill(newChat(), 'Another');
                expect(await goesAlong(), ['new']);
                await empty();
              case 'is there after a restart':
                await restart();
                expect(input.text, 'Shared');
                expect(await goesAlong(), ['new']);
                await empty();
            }
            // What is there now is sent with every recording left.
            expect(input.text, draft);
            expect(await goesAlong(), unorderedEquals(all));
          });
        });
      }
    }

    test('takes its recording along to the kind of chat it follows to',
        () async {
      var now = DateTime(2026, 3, 14);
      await withClock(Clock(() => now), () async {
        await binding.bind(newChat());
        await binding.applyPrefill(newChat(), 'Shared', follows: (_) => true);
        final came = binding.takesRecordingsAfter(newChat());
        now = now.add(const Duration(seconds: 5));
        final other = (
          owner: (
            backend: 'direct',
            account: 'a',
            principal: 'p',
            session: null,
          ),
          scope: 'new:',
          chatId: '',
          store: drafts,
          temporary: false,
        );
        await binding.bind(other);
        expect(input.text, 'Shared');
        expect(binding.takesRecordingsAfter(other), came);
      });
    });

    test('is back alone when a send that emptied the box is refused', () async {
      await drafts.save('new:', '', snapshot('My draft'));
      await binding.bind(newChat());
      await binding.applyPrefill(newChat(), 'Shared');
      await pumpEventQueue();
      binding.emptyFor(1);
      await pumpEventQueue();
      expect(input.text, isEmpty);
      await binding.flush();
      expect(await drafts.read('new:', ''), snapshot('My draft'));

      input.replacePlainText('Shared');
      await pumpEventQueue();
      await restart();
      expect(input.text, 'Shared');
      binding.emptyFor(1);
      await pumpEventQueue();
      await binding.bind(at('chat', 'made'));
      await binding.bind(newChat());
      expect(input.text, 'My draft');
    });

    test('is not lost with a covered draft that cannot be read', () async {
      for (final covered in [
        3,
        'My draft',
        {'v': 9},
        {'v': 1, 'text': 7},
      ]) {
        await drafts.save(
          'new:',
          '',
          jsonEncode({
            ...jsonDecode(snapshot('Shared')) as Map,
            'covered': covered,
          }),
        );
        await restart();
        expect(input.text, 'Shared');
        await empty();
        expect(input.text, isEmpty);
        await binding.flush();
        expect(await drafts.read('new:', ''), isNull);

        // Nor is it taken for the draft once the text was sent.
        final shown = snapshot('Shared');
        await drafts.save(
          'new:',
          '',
          jsonEncode({...jsonDecode(shown) as Map, 'covered': covered}),
        );
        await drafts.clearIfUnchanged('new:', '', shown);
        expect(await drafts.read('new:', ''), isNull);
      }
    });

    for (final deleted in [true, false]) {
      test('is sent though its draft cannot be put back, the chat being '
          '${deleted ? 'deleted' : 'out of reach'}', () async {
        final open = at('chat', 'made');
        await binding.bind(open);
        input.replacePlainText('My draft');
        await binding.applyPrefill(open, 'Shared');
        await binding.flush();
        if (deleted) {
          await server.customStatement(
            "UPDATE chats SET deleted = 1 WHERE id = 'made'",
          );
        } else {
          await server.customStatement(
            'CREATE TRIGGER stuck BEFORE UPDATE ON composer_drafts '
            "BEGIN SELECT RAISE(ABORT, 'stuck'); END",
          );
        }
        await binding.markSent(open, input.snapshotDraft());
        final left = await drafts.read('chat', 'made');
        expect(left, deleted ? isNull : contains('My draft'));
      });
    }

    test('gives way to a newer one, though the older one waited longer', () async {
      final slow = _SlowStore(local);
      ComposerDraftContext on(ComposerDraftStore store) => (
        owner: newChat().owner,
        scope: 'new:',
        chatId: '',
        store: store,
        temporary: false,
      );
      final first = binding.bind(on(slow));
      final older = binding.applyPrefill(newChat(), 'Older');
      await pumpEventQueue();
      final second = binding.bind(on(drafts));
      await second;
      expect(await binding.applyPrefill(newChat(), 'Newer'), isTrue);
      slow.gate.complete();
      await first;
      expect(await older, isFalse);
      expect(input.text, 'Newer');
    });

    test('moves to another backend without the draft, which stays in the chat '
        'it was in', () async {
      final other = ComposerDraftStore(local);
      final moved = (
        owner: (backend: 'hermes', account: 'h', principal: 'p', session: null),
        scope: 'new:hermes:h:',
        chatId: '',
        store: other,
        temporary: false,
      );
      await drafts.save('new:', '', snapshot('My draft'));
      await binding.bind(newChat());
      await binding.applyPrefill(newChat(), 'Shared', follows: (_) => true);
      await binding.bind(moved);
      await binding.flush();
      await drafts.flush();
      expect(input.text, 'Shared');
      final (:shown, :covered) = uncoverDraft(
        (await other.read('new:hermes:h:', ''))!,
      );
      expect(shown, snapshot('Shared'));
      expect(covered?.draft, isNull);
      expect(await drafts.read('new:', ''), snapshot('My draft'));
    });

    test('moves between two chats with drafts of their own and back, and takes '
        'neither along', () async {
      final other = ComposerDraftStore(local);
      final there = (
        owner: (backend: 'hermes', account: 'h', principal: 'p', session: null),
        scope: 'new:hermes:h:',
        chatId: '',
        store: other as ComposerDraftStore?,
        temporary: false,
      );
      await drafts.save('new:', '', snapshot('My draft'));
      await other.save('new:hermes:h:', '', snapshot('Hermes draft'));
      await binding.bind(there);
      expect(input.text, 'Hermes draft');
      await binding.bind(newChat());
      await binding.applyPrefill(newChat(), 'Shared', follows: (_) => true);
      for (final (next, draft) in [
        (there, 'Hermes draft'),
        (newChat(), 'My draft'),
        (there, 'Hermes draft'),
      ]) {
        await binding.bind(next);
        await binding.flush();
        expect(input.text, 'Shared');
        final (:shown, :covered) = uncoverDraft(
          (await next.store!.read(next.scope, ''))!,
        );
        expect(shown, snapshot('Shared'));
        expect(covered?.draft, snapshot(draft));
      }
      await drafts.flush();
      expect(await drafts.read('new:', ''), snapshot('My draft'));
      await empty();
      expect(input.text, 'Hermes draft');
    });

    ComposerDraftContext on(
      ComposerDraftStore store, {
      String backend = 'account',
    }) => (
      owner: (backend: backend, account: 'a', principal: 'p', session: null),
      scope: 'new:',
      chatId: '',
      store: store,
      temporary: false,
    );

    test('typed before the first read, does not take that draft into another '
        'database', () async {
      final there = ComposerDraftStore(local);
      await drafts.save('new:', '', snapshot('My draft'));
      await there.save('new:', '', snapshot('Other draft'));
      final held = _HeldStore(server);
      final bound = binding.bind(on(held));
      await pumpEventQueue();
      input.replacePlainText('Typed');
      await pumpEventQueue();
      await binding.bind(on(there));
      held.gate.complete();
      await bound;
      await held.flush();
      await pumpEventQueue();
      expect(input.text, 'Typed');
      await empty();
      expect(input.text, 'Other draft');
      await binding.flush();
      expect(await there.read('new:', ''), snapshot('Other draft'));
      expect(await drafts.read('new:', ''), contains('My draft'));
    });

    test('is sent before the first read, and does not come back', () async {
      await drafts.save('new:', '', snapshot('My draft'));
      final held = _HeldStore(server);
      final bound = binding.bind(on(held));
      await pumpEventQueue();
      input.replacePlainText('Sent');
      await pumpEventQueue();
      final sent = input.snapshotDraft();
      await binding.bind(at('chat', 'other'));
      final marked = binding.markSent(on(held), sent);
      held.gate.complete();
      await marked;
      await bound;
      await pumpEventQueue();
      await binding.bind(on(held));
      expect(input.text, 'My draft');
      await binding.flush();
      expect(await drafts.read('new:', ''), snapshot('My draft'));
    });

    test('says the same as the draft it is brought to, and both stay', () async {
      await drafts.save('new:', '', snapshot('The same'));
      await binding.bind(temporary());
      input.replacePlainText('The same');
      await pumpEventQueue();
      await binding.bind(newChat());
      await binding.flush();
      final sent = input.snapshotDraft();
      await binding.bind(at('chat', 'made'), preserveInput: true);
      await binding.markSent(newChat(), sent);
      await empty();
      await binding.bind(newChat());
      expect(input.text, 'The same');
      expect(await drafts.read('new:', ''), snapshot('The same'));
    });

    test('moves to a chat where it was put in before, and is there once',
        () async {
      final there = ComposerDraftStore(local);
      await there.save('new:', '', snapshot('Hermes draft'));
      final hermes = on(there, backend: 'hermes');
      await binding.bind(hermes);
      await binding.applyPrefill(hermes, 'Shared', follows: (_) => true);
      await binding.bind(at('chat', 'other'));
      await binding.bind(newChat());
      await binding.applyPrefill(newChat(), 'Shared', follows: (_) => true);
      await binding.bind(hermes);
      await binding.flush();
      expect(input.text, 'Shared');
      final sent = input.snapshotDraft();
      await binding.bind((
        owner: hermes.owner,
        scope: 'chat',
        chatId: 'made',
        store: there,
        temporary: false,
      ), preserveInput: true);
      await binding.markSent(hermes, sent);
      await empty();
      await binding.bind(hermes);
      expect(input.text, 'Hermes draft');
      expect(await there.read('new:', ''), snapshot('Hermes draft'));
    });

    test('put in while a message is sent does not bring that message back',
        () async {
      final open = at('chat', 'made');
      await binding.bind(open);
      input.replacePlainText('Sent');
      await pumpEventQueue();
      final sent = input.snapshotDraft();
      await binding.applyPrefill(open, 'Shared');
      await binding.markSent(open, sent);
      expect(input.text, 'Shared');
      await empty();
      expect(input.text, isEmpty);
      expect(await drafts.read('chat', 'made'), isNull);
    });

    test('is edited and covered by another: the drafts are joined', () async {
      await drafts.save('new:', '', snapshot('My draft'));
      await binding.bind(newChat());
      await binding.applyPrefill(newChat(), 'Shared');
      input.replacePlainText('Shared, and more');
      await pumpEventQueue();
      await binding.applyPrefill(newChat(), 'Second');
      expect(input.text, 'Second');
      await binding.applyPrefill(newChat(), 'Third');
      await restart();
      expect(input.text, 'Third');
      await empty();
      expect(input.text, 'My draft\nShared, and more');
      await empty();
      expect(input.text, isEmpty);
    });

    for (final away in [false, true]) {
      test('is posted${away ? ' while another chat shows' : ''}, and the draft '
          'is back', () async {
        await drafts.save('new:', '', snapshot('My draft'));
        await binding.bind(newChat());
        await binding.applyPrefill(newChat(), 'Shared');
        if (away) await binding.bind(at('chat', 'other'));
        await binding.takeOutSent(
          newChat(),
          (draft) => draft == snapshot('Shared') ? '' : draft,
        );
        if (away) await binding.bind(newChat());
        expect(input.text, 'My draft');
        expect(await drafts.read('new:', ''), snapshot('My draft'));
      });
    }

    for (final (typed, left) in [
      (['Shared, and more'], ', and more'),
      (['', 'Shared, and more'], 'Shared, and more'),
      (['Other', 'Shared, and more'], 'Shared, and more'),
      (['', 'Shared'], 'Shared'),
    ]) {
      for (final away in [false, true]) {
        test('is posted while $typed is typed${away ? ', then another chat '
                  'shows' : ''}: "$left" stays', () async {
          await binding.bind(newChat());
          await binding.applyPrefill(newChat(), 'Shared');
          String without(String draft) => draft.replaceFirst('Shared', '');
          binding.postBegins(newChat(), without);
          for (final text in typed) {
            input.replacePlainText(text);
            await pumpEventQueue();
          }
          if (away) await binding.bind(at('chat', 'other'));
          await binding.takeOutSent(newChat(), without);
          if (away) await binding.bind(newChat());
          expect(input.text, left);
          await binding.flush();
          final row = await drafts.read('new:', '');
          expect(uncoverDraft(row!).shown, snapshot(left));
        });
      }
    }

    test('goes along when the chat turns temporary, and the draft under it is '
        'never seen there', () async {
      await drafts.save('new:', '', snapshot('My draft'));
      await binding.bind(newChat());
      await binding.applyPrefill(newChat(), 'Shared');
      await binding.bind(temporary());
      await drafts.flush();
      expect(input.text, 'Shared');
      expect(await drafts.read('new:', ''), snapshot('My draft'));

      await empty();
      expect(input.text, isEmpty);
      await binding.bind(at('chat', 'other'));
      await binding.bind(temporary());
      expect(input.text, isEmpty);

      input.replacePlainText('Only here');
      await pumpEventQueue();
      await binding.takeOutSent(temporary(), (_) => '');
      expect(input.text, isEmpty);

      await binding.bind(newChat());
      expect(input.text, 'My draft');
      await binding.flush();
      expect(await drafts.read('new:', ''), snapshot('My draft'));
    });

    test('goes along when the chat is no longer temporary, over the draft '
        'there', () async {
      await drafts.save('new:', '', snapshot('My draft'));
      await binding.bind(temporary());
      expect(input.text, isEmpty);
      input.replacePlainText('Temporary draft');
      await binding.applyPrefill(temporary(), 'Shared');
      await empty();
      expect(input.text, 'Temporary draft');
      await binding.bind(newChat());
      expect(input.text, 'Temporary draft');
      await binding.flush();
      await restart();
      expect(input.text, 'Temporary draft');
      await empty();
      expect(input.text, 'My draft');
    });

    for (final emptied in [true, false]) {
      test('is ${emptied ? 'emptied' : 'kept'} as the chat stops being '
          'temporary and its draft ${emptied ? 'is read' : 'cannot be read'}',
          () async {
        final slow = _SlowStore(server);
        await drafts.save('new:', '', snapshot('My draft'));
        await binding.dispose();
        final failures = <bool>[];
        binding = ComposerDraftBinding(
          input,
          onFailure: (loading, _) => failures.add(loading),
        );
        await binding.bind(temporary());
        input.replacePlainText('Typed here');
        await pumpEventQueue();
        final bound = binding.bind((
          owner: newChat().owner,
          scope: 'new:',
          chatId: '',
          store: slow,
          temporary: false,
        ));
        await pumpEventQueue();
        if (emptied) {
          slow.gate.complete();
          input.replacePlainText('');
        } else {
          slow.gate.completeError(StateError('Synthetic disk failure'));
        }
        await bound;
        await binding.flush();
        expect(input.text, emptied ? 'My draft' : 'Typed here');
        expect(failures, emptied ? isEmpty : [true]);
        if (!emptied) {
          await restart();
          expect(input.text, 'Typed here');
          await empty();
        }
        expect(input.text, 'My draft');
      });
    }

    // Each writes the row before its draft was read in this run, the read
    // being held back until the box has moved on.
    for (final (what, shows) in [
      ('brought from a temporary chat, then another chat opens', 'Typed'),
      ('brought from a temporary chat, then temporary again', 'My draft'),
      ('brought from a temporary chat, then the box closes', 'Typed'),
      ('typed at once, then another chat opens', 'Typed'),
      ('typed at once and emptied, then another chat opens', 'My draft'),
      ('typed at once, then temporary', 'My draft'),
      ('typed before the storage was there', 'Typed'),
      ('put in and moved here with its backend', 'Typed'),
    ]) {
      test('keeps the unread draft: $what', () async {
        final slow = _SlowStore(server);
        await drafts.save('new:', '', snapshot('My draft'));
        final here = (
          owner: newChat().owner,
          scope: 'new:',
          chatId: '',
          store: slow as ComposerDraftStore?,
          temporary: false,
        );
        final first = switch (what) {
          _ when what.startsWith('brought') => temporary(),
          'typed before the storage was there' => (
            owner: here.owner,
            scope: here.scope,
            chatId: '',
            store: null,
            temporary: false,
          ),
          'put in and moved here with its backend' => (
            owner: (
              backend: 'hermes',
              account: 'h',
              principal: 'p',
              session: null,
            ),
            scope: 'new:hermes:h:',
            chatId: '',
            store: ComposerDraftStore(local),
            temporary: false,
          ),
          _ => here,
        };
        final opened = binding.bind(first);
        await pumpEventQueue();
        if (what.startsWith('put in')) {
          await binding.applyPrefill(first, 'Typed', follows: (_) => true);
        } else {
          input.replacePlainText('Typed');
        }
        await pumpEventQueue();
        final bound = first == here ? opened : binding.bind(here);
        await pumpEventQueue();
        if (what.contains('emptied')) {
          input.replacePlainText('');
          await pumpEventQueue();
        }
        if (what.contains('another chat')) {
          await binding.bind(at('chat', 'other'));
          expect(input.text, isEmpty);
        } else if (what.endsWith('temporary') || what.endsWith('again')) {
          await binding.bind(temporary());
          expect(input.text, 'Typed');
        } else if (what.endsWith('closes')) {
          await binding.dispose();
        }
        slow.gate.complete();
        await bound;
        await binding.flush();
        await pumpEventQueue();
        await slow.flush();

        await restart();
        expect(input.text, shows);
        if (shows != 'My draft') await empty();
        expect(input.text, 'My draft');
      });
    }

    test('leaves a draft still being read alone when the chat turns temporary',
        () async {
      await drafts.save('new:', '', snapshot('My draft'));
      final bound = binding.bind(newChat());
      await Future<void>.value();
      await Future<void>.value();
      expect(binding.isLoading, isTrue);
      await binding.bind(temporary());
      await bound;
      await drafts.flush();
      expect(input.text, isEmpty);
      expect(await drafts.read('new:', ''), snapshot('My draft'));
    });

    test('is emptied for a send, and words dictated after that are kept over '
        'the draft though another chat shows', () async {
      await drafts.save('new:', '', snapshot('My draft'));
      await binding.bind(newChat());
      await binding.applyPrefill(newChat(), 'Shared');
      binding.emptyFor(1);
      await pumpEventQueue();
      await binding.bind(at('chat', 'other'));
      expect(
        await binding.applyDictation(newChat(), '', snapshot('Said')),
        isTrue,
      );
      await binding.bind(newChat());
      expect(input.text, 'Said');
      await empty();
      expect(input.text, 'My draft');
    });
  });
}
