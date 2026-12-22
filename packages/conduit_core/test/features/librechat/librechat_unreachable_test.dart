import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_model_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Preferred extends PreferredBackendController {
  @override
  PreferredBackend build() => PreferredBackend.libreChat;
}

final class _NoChatOpen extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

/// The screen while a LibreChat reply runs and its server goes away.
void main() {
  late FakeLibreChatServer fake;
  late ProviderContainer container;
  late bool online;
  late List<StreamController<Uint8List>> streams;
  late Completer<void> following;
  late StreamController<bool> screen;
  late StreamIterator<bool> awake;

  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);

  setUp(() async {
    PreferencesStore.installLoader(() async => InMemoryKeyValueStore());
    await PreferencesStore.ensureInitialized();
    addTearDown(PreferencesStore.debugReset);
    online = true;
    streams = [];
    following = Completer<void>();
    screen = StreamController<bool>();
    awake = StreamIterator(screen.stream);
    fake = FakeLibreChatServer()
      ..addUser()
      ..on('POST', '/api/agents/chat/([^/]+)', (request, match) =>
          FakeLibreChatResponse.json({
            'streamId': 'c1',
            'conversationId': 'c1',
            'generationCreatedAt': 7,
            'status': 'started',
          }))
      ..on('POST', '/api/agents/chat/abort', (request, match) =>
          throw const SocketException('Network is unreachable'))
      ..on('GET', '/api/agents/chat/stream/c1', (request, match) {
        if (!online) throw const SocketException('Network is unreachable');
        streams.add(StreamController<Uint8List>());
        if (!following.isCompleted) following.complete();
        if (request.uri.queryParameters['resume'] == 'true') {
          streams.last.add(
            utf8.encode('data: {"sync":true,"resumeState":{}}\n\n'),
          );
        }
        return FakeLibreChatResponse(
          200,
          contentType: 'text/event-stream',
          stream: streams.last.stream,
        );
      })
      ..on('GET', '/api/agents/chat/status/c1', (request, match) {
        if (!online) throw const SocketException('Network is unreachable');
        return FakeLibreChatResponse.json({'active': true, 'createdAt': 7});
      })
      ..on('GET', '/api/endpoints', (request, match) =>
          FakeLibreChatResponse.json({
            'Ollama': {'type': 'custom'},
          }))
      ..on('GET', '/api/models', (request, match) =>
          FakeLibreChatResponse.json({
            'Ollama': ['llama3.2'],
          }))
      ..on('GET', '/api/agents', (request, match) =>
          FakeLibreChatResponse.json({'data': <Object>[], 'has_more': false}));
    final libreChatDb = AppDatabase(NativeDatabase.memory());
    final owuiDb = AppDatabase(NativeDatabase.memory());
    final directDb = AppDatabase(NativeDatabase.memory());
    container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: owuiDb),
        preferredBackendProvider.overrideWith(_Preferred.new),
        secureStorageProvider.overrideWithValue(InMemorySecureKeyValueStore()),
        libreChatHttpAdapterProvider.overrideWithValue(fake),
        libreChatDatabaseProvider.overrideWithValue(libreChatDb),
        directLocalDatabaseProvider.overrideWithValue(directDb),
        isOnlineProvider.overrideWithValue(true),
        activeConversationProvider.overrideWith(_NoChatOpen.new),
        isAuthenticatedProvider2.overrideWithValue(false),
        reviewerModeProvider.overrideWithValue(false),
        socketServiceProvider.overrideWithValue(null),
        apiServiceProvider.overrideWithValue(null),
        libreChatTurnSleepProvider.overrideWithValue(
          (_) => Future<void>.delayed(Duration.zero),
        ),
        libreChatStopFallbackProvider.overrideWithValue(Duration.zero),
        chatWakelockToggleProvider.overrideWithValue(({
          required bool enable,
        }) async => screen.add(enable)),
      ],
    );
    addTearDown(() async {
      container.dispose();
      for (final stream in streams) {
        unawaited(stream.close());
      }
      await libreChatDb.close();
      await owuiDb.close();
      await directDb.close();
    });
    container
      ..listen(chatMessagesProvider, (_, _) {})
      ..listen(chatWakelockCoordinatorProvider, (_, _) {});
    const server = LibreChatServer(baseUrl: 'https://chat.example.com');
    final auth = LibreChatAuthService(server, adapter: fake);
    final signedIn = await auth.signIn(
      email: 'dev@example.com',
      password: 'devpassword',
    ) as LibreChatSignedIn;
    auth.close();
    await container
        .read(libreChatAccountsProvider)
        .saveSignedIn(server: server, session: signedIn.session);
    await container.read(libreChatSessionProvider.future);
    final catalog = await container.read(libreChatModelCatalogProvider.future);
    container.read(selectedModelProvider.notifier).set(catalog.single);
  });

  /// What the screen is told next: to stay awake, or that it may sleep.
  Future<bool> told() async {
    check(await awake.moveNext()).isTrue();
    return awake.current;
  }

  bool running() =>
      container.read(chatMessagesProvider).last.isStreaming &&
      container.read(localChatGenerationActiveProvider);

  /// Has a reply under way, then loses the server, until the screen may sleep.
  Future<void> replyThenOffline() async {
    await sendMessageWithContainer(container, 'Hi', null);
    await following.future;
    check(await told()).isTrue();
    online = false;
    unawaited(streams.last.close());
    check(await told()).isFalse();
  }

  test('the screen may sleep while the server of a running reply cannot be '
      'reached, and stays awake again once it says something', () async {
    await replyThenOffline();
    check(running()).isTrue();

    online = true;
    check(await told()).isTrue();
    check(running()).isTrue();
  });

  test('a reply stopped while its server cannot be reached leaves the next '
      'one its screen', () async {
    await replyThenOffline();

    final run = container.read(libreChatRunRegistryProvider);
    await run.stop(run.forConversation('c1')!);
    check(running()).isFalse();

    final release = holdLocalChatGeneration(container);
    check(await told()).isTrue();
    release();
    check(await told()).isFalse();
  });
}
