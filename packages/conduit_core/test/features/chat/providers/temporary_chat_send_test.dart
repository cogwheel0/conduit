import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing/openwebui_storage_overrides.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// A server that answers every chat at once, and holds the settings a send
/// waits for while [settings] is out.
final class _Server implements HttpClientAdapter {
  Completer<void>? settings;
  final settingsAsked = Completer<void>();
  final created = <Object?>[];
  final completions = <Map<String, dynamic>>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    Object body = const <String, dynamic>{};
    var status = 200;
    switch (options.path) {
      case '/api/v1/users/user/settings':
        if (!settingsAsked.isCompleted) settingsAsked.complete();
        await settings?.future;
      case '/api/v1/chats/new':
        created.add(options.data);
        body = <String, dynamic>{
          'id': 'server-chat',
          'title': 'New Chat',
          'chat': <String, dynamic>{},
          'created_at': 1782000000,
          'updated_at': 1782000000,
        };
      case '/api/chat/completions':
        completions.add(
          jsonDecode(jsonEncode(options.data)) as Map<String, dynamic>,
        );
        body = const <String, dynamic>{
          'choices': [
            {
              'message': {'content': 'Two herons.'},
            },
          ],
        };
      default:
        status = 404;
    }
    return ResponseBody.fromString(
      jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: ['application/json; charset=utf-8'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  ProviderContainer signedInTo(_Server server) {
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'server',
        name: 'Server',
        url: 'https://server.example.test',
      ),
      workerManager: WorkerManager(),
    );
    api.dio.httpClientAdapter = server;
    api.dio.interceptors.clear();
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(),
        apiServiceProvider.overrideWithValue(api),
        isAuthenticatedProvider2.overrideWithValue(true),
        selectedModelProvider.overrideWithValue(
          const Model(id: 'model-1', name: 'Model 1'),
        ),
        reviewerModeProvider.overrideWithValue(false),
        socketServiceProvider.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);
    container
      ..listen(chatMessagesProvider, (_, _) {})
      ..listen(activeConversationProvider, (_, _) {})
      ..listen(pendingFolderIdProvider, (_, _) {})
      // As the composer does: unheard, the switch falls back.
      ..listen(temporaryChatEnabledProvider, (_, _) {})
      ..read(temporaryChatEnabledProvider.notifier).set(true);
    return container;
  }

  // The switch is a new chat's again as soon as New Chat is pressed, while
  // the message sent before it still waits for the account's settings.
  test('a temporary message is not stored when New Chat is pressed before it '
      'has gone out', () async {
    final server = _Server()..settings = Completer<void>();
    final container = signedInTo(server);
    final sent = sendMessageWithContainer(container, 'Any herons?', null);
    final ended = sent.then<Object?>((_) => null, onError: (Object e) => e);
    await server.settingsAsked.future;

    startNewChat(container);
    check(container.read(temporaryChatEnabledProvider)).isFalse();
    server.settings!.complete();

    final outcome = await ended;
    check(server.created).isEmpty();
    check(outcome).isA<ChatSendNotSent>();
    check(server.completions).isEmpty();
    check(container.read(activeConversationProvider)).isNull();
  });

  test('a temporary chat started in a folder names it in every request, and is '
      'not stored', () async {
    final server = _Server();
    final container = signedInTo(server);
    container.read(pendingFolderIdProvider.notifier).set('folder-1');

    await sendMessageWithContainer(container, 'Any herons?', null);
    await sendMessageWithContainer(container, 'And egrets?', null);
    await regenerateMessage(container, 'And egrets?', null);

    check(server.created).isEmpty();
    check(server.completions.map((body) => body['folder_id']))
        .deepEquals(['folder-1', 'folder-1', 'folder-1']);
    final chat = container.read(activeConversationProvider)!;
    check(isTemporaryChat(chat.id)).isTrue();
    // Where Save Chat files it.
    check(chat.folderId).equals('folder-1');
    check(container.read(pendingFolderIdProvider)).isNull();
  });

  test('a stored chat is found in its folder by the server itself', () async {
    final server = _Server();
    final container = signedInTo(server);
    container.read(temporaryChatEnabledProvider.notifier).set(false);
    container.read(pendingFolderIdProvider.notifier).set('folder-1');

    await sendMessageWithContainer(container, 'Any herons?', null);

    check(server.created).length.equals(1);
    check(server.completions.single.containsKey('folder_id')).isFalse();
  });
}
