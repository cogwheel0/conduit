import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_model_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/answering_chats.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../support/scripted_librechat_chat.dart';

final class _Preferred extends PreferredBackendController {
  @override
  PreferredBackend build() => PreferredBackend.libreChat;
}

final class _ActiveConversation extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

final class _IdleSyncEngine extends SyncEngine {
  @override
  Future<PullResult?> requestPull({required String reason}) =>
      Future<PullResult?>.value(null);
}

const _first = [('u-srv', 'Write a lot'), ('a-srv', 'Once, and to the end')];
const _second = [('u-2', 'And the ebb?'), ('a-2', 'Then it falls')];

/// What becomes of a LibreChat reply whose account's client is replaced while it
/// is written: as the session ends, and also with one that goes on.
void main() {
  const server = LibreChatServer(baseUrl: 'https://chat.example.com');
  late FakeLibreChatServer fake;
  late ScriptedLibreChat chat;
  late ProviderContainer container;
  late List<AppDatabase> databases;
  late int waits;

  Future<void> signIn({
    String email = 'dev@example.com',
    String password = 'devpassword',
  }) async {
    final auth = LibreChatAuthService(server, adapter: fake);
    final signedIn = await auth.signIn(
      email: email,
      password: password,
    ) as LibreChatSignedIn;
    auth.close();
    await container
        .read(libreChatAccountsProvider)
        .saveSignedIn(server: server, session: signedIn.session);
    await container.read(libreChatSessionProvider.future);
  }

  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);

  setUp(() async {
    PreferencesStore.installLoader(() async => InMemoryKeyValueStore());
    await PreferencesStore.ensureInitialized();
    fake = FakeLibreChatServer()..addUser();
    chat = ScriptedLibreChat(fake);
    waits = 0;
    databases = [
      for (var i = 0; i < 3; i++) AppDatabase(NativeDatabase.memory()),
    ];
    final [libreChat, openWebUi, direct] = databases;
    container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: openWebUi),
        preferredBackendProvider.overrideWith(_Preferred.new),
        secureStorageProvider.overrideWithValue(InMemorySecureKeyValueStore()),
        libreChatHttpAdapterProvider.overrideWithValue(fake),
        libreChatDatabaseProvider.overrideWith((ref) {
          final session = ref.watch(libreChatSessionProvider).asData?.value;
          return session is LibreChatSignedInState ? libreChat : null;
        }),
        directLocalDatabaseProvider.overrideWithValue(direct),
        isOnlineProvider.overrideWithValue(true),
        activeConversationProvider.overrideWith(_ActiveConversation.new),
        isAuthenticatedProvider2.overrideWithValue(false),
        reviewerModeProvider.overrideWithValue(false),
        socketServiceProvider.overrideWithValue(null),
        apiServiceProvider.overrideWithValue(null),
        syncEngineProvider.overrideWith(_IdleSyncEngine.new),
        legacyConversationCachePurgerProvider.overrideWith(
          (ref) => () async {},
        ),
        // A turn of the event loop, so that trying without end holds nothing up.
        libreChatTurnSleepProvider.overrideWithValue((_) {
          waits++;
          return Future<void>(() {});
        }),
      ],
    );
    container
      ..listen(chatMessagesProvider, (_, _) {})
      // Something always asks for it in the app.
      ..listen(libreChatHttpClientProvider, (_, _) {});
    await signIn();
    final catalog = await container.read(libreChatModelCatalogProvider.future);
    container.read(selectedModelProvider.notifier).set(catalog.single);
  });

  tearDown(() async {
    for (final stream in chat.streams) {
      if (!stream.isClosed) await stream.close();
    }
    container.dispose();
    for (final database in databases) {
      await database.close();
    }
    PreferencesStore.debugReset();
  });

  ChatMessage reply() => container.read(chatMessagesProvider).last;

  /// Until [ok], or more tries than any reply is worth.
  Future<void> settles(bool Function() ok) async {
    for (var turn = 0; turn < 400 && !ok(); turn++) {
      await Future<void>(() {});
    }
  }

  /// A reply is under way in a new chat.
  Future<void> writing() async {
    final opened = chat.nextStream;
    final send = sendMessageWithContainer(container, 'Write a lot', null);
    await opened;
    chat
      ..created('u-srv', 'Write a lot')
      ..text('a-srv', 'Once');
    await send;
    await settles(
      () => container.read(streamingContentProvider)?.contains('Once') ?? false,
    );
    check(reply().isStreaming).isTrue();
  }

  /// The server has these messages of the chat, a question first.
  void saves(List<(String id, String text)> messages) => fake.addConversation(
    'conv-new',
    title: 'Tides',
    messageList: [
      for (final (index, (id, text)) in messages.indexed)
        {
          'messageId': id,
          'parentMessageId': index == 0
              ? '00000000-0000-0000-0000-000000000000'
              : messages[index - 1].$1,
          'isCreatedByUser': index.isEven,
          'text': text,
          if (index.isOdd)
            'content': [
              {'type': 'text', 'text': text},
            ],
          'createdAt': '2026-10-18T10:00:0$index.000Z',
        },
    ],
  );

  /// The server finished the reply while nobody listened, and knows it no more.
  void finished() {
    fake.on(
      'GET',
      '/api/agents/chat/stream/conv-new',
      (request, match) => FakeLibreChatResponse.json({
        'error': 'Stream not found',
        'message': 'The generation job does not exist or has expired.',
      }, statusCode: 404),
    );
    saves(_first);
  }

  /// The server ends the account's session, which its next renewal hears.
  Future<void> sessionEnds() async {
    fake.endSessions();
    final handle = container.read(libreChatSessionHandleProvider)!;
    await check(handle.renewAfterRefusal(handle.current!.accessToken))
        .throws<LibreChatSessionExpiredException>();
    await settles(
      () =>
          container.read(libreChatSessionProvider).value
              is LibreChatNeedsSignIn,
    );
  }

  /// As closing the client breaks off its connections.
  Future<void> breaksOff() => chat.streams.last.close();

  int asks() => fake.requests
      .where((request) => request.uri.path.contains('/agents/chat/'))
      .length;

  for (final (what, before) in [
    (
      'after its session ended',
      () async {
        await sessionEnds();
        await breaksOff();
      },
    ),
    (
      'after its session ended, which the reply hears first',
      () async {
        fake.endSessions();
        await breaksOff();
        await settles(
          () =>
              container.read(libreChatSessionProvider).value
                  is LibreChatNeedsSignIn,
        );
      },
    ),
    ('while its session goes on', () async {}),
  ]) {
    test(
      'a reply goes on once its account has signed in again $what',
      () async {
        await writing();
        container.read(chatDraftQueueProvider.notifier).enqueue('And the ebb?');
        await before();
        await settles(() => false);
        check(reply().isStreaming).isTrue();
        final (asked, waited) = (asks(), waits);
        await settles(() => false);
        check((asks(), waits)).equals((asked, waited));

        finished();
        chat.startAnswers.add((_) {
          saves([..._first, ..._second]);
          return FakeLibreChatResponse.json({
            'streamId': 'conv-new',
            'conversationId': 'conv-new',
            'generationCreatedAt': 43,
            'status': 'started',
          });
        });
        await signIn();
        if (!chat.streams.last.isClosed) await breaksOff();
        await settles(() => reply().content == _second.last.$2);
        check(chat.starts).length.equals(2);
        check(chat.starts.last['parentMessageId']).equals('a-srv');
        final shown = container.read(chatMessagesProvider);
        check([for (final message in shown) (message.id, message.content)])
            .deepEquals([..._first, ..._second]);
        check(shown.every((message) => message.error == null)).isTrue();
      },
    );
  }

  test(
    'a reply the server still writes is followed with the new session',
    () async {
      await writing();
      await sessionEnds();
      await breaksOff();
      final opened = chat.nextStream;
      await signIn();
      await opened;
      chat.finish('a-srv', 'Once, and to the end');
      await settles(() => !reply().isStreaming);
      check(reply().content).equals('Once, and to the end');
    },
  );

  test('a reply of an account that was left ends, and asks nothing of the '
      'next one', () async {
    for (final active in ['its session gone', 'its session good']) {
      if (active.endsWith('gone')) {
        await writing();
        await sessionEnds();
      } else {
        container.read(activeConversationProvider.notifier).set(null);
        await signIn();
        await writing();
      }
      final asked = asks();
      fake.addUser(email: 'bo@example.com', password: 'bopassword');
      await signIn(email: 'bo@example.com', password: 'bopassword');
      if (!chat.streams.last.isClosed) await breaksOff();
      await settles(() => container.read(answeringChatIdsProvider).isEmpty);
      await settles(() => false);
      check(because: active, asks()).equals(asked);
      check(
        because: active,
        container.read(answeringChatIdsProvider),
      ).isEmpty();
    }
  });

  test('stop without a session ends the reply at once', () async {
    await writing();
    await sessionEnds();
    await breaksOff();
    container.read(stopGenerationProvider)();
    check(reply().isStreaming).isFalse();
    check(reply().content).equals('Once');
  });
}
