import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../../support/on_fake_time.dart';

const _chat = 'chat-robin';

class _TestClock implements SyncClock {
  @override
  int nowEpochSeconds() => clock.now().millisecondsSinceEpoch ~/ 1000;
}

/// Open WebUI over HTTP, for the reads the open page makes itself.
class _Web implements HttpClientAdapter {
  _Web(this.server);

  final FakeOpenWebUiServer server;

  /// Once set, the page's next read of the chat waits for it, with the copy
  /// the server had when it was asked.
  Completer<void>? holdRead;
  final Completer<void> readHeld = Completer<void>();

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    ResponseBody json(Object? body) => ResponseBody.fromString(
      jsonEncode(body),
      200,
      headers: {
        'content-type': ['application/json'],
      },
    );
    switch (options.path) {
      case '/api/v1/chats/$_chat':
        final reply = json(server.getChatById(_chat));
        final hold = holdRead;
        if (hold != null && !readHeld.isCompleted) {
          readHeld.complete();
          await hold.future;
        }
        return reply;
      case '/api/v1/chats/$_chat/runs' || '/api/tasks/chat/$_chat':
        return json({
          'run_ids': server.getTaskIdsByChat(_chat),
          'task_ids': server.getTaskIdsByChat(_chat),
        });
      default:
        return json(const <String, Object?>{});
    }
  }

  @override
  void close({bool force = false}) {}
}

/// The sync engine's client, which can lose the server.
class _Client extends FakeSyncApiClient {
  _Client(super.server);

  bool offline = false;

  @override
  Future<Map<String, dynamic>?> getChatRaw(String id) async {
    if (offline) throw StateError('no connection');
    return super.getChatRaw(id);
  }
}

Map<String, Object?> _history(List<(String, bool)> messages) => {
  'title': 'Birds',
  'history': {
    'currentId': 'm${messages.length - 1}',
    'messages': {
      for (final (index, (content, done)) in messages.indexed)
        'm$index': {
          'id': 'm$index',
          'parentId': index == 0 ? null : 'm${index - 1}',
          'childrenIds': [if (index < messages.length - 1) 'm${index + 1}'],
          'role': index.isEven ? 'user' : 'assistant',
          'content': content,
          if (index.isOdd) 'done': done,
          'timestamp': index + 1,
        },
    },
  },
};

// The page follows an answer another client started, and reads the chat once
// more as it ends. That read can be older than what the store got meanwhile,
// which the page does not take while it follows.
void main() {
  for (final (name, offline) in [
    ('', false),
    (', also when the read after it fails', true),
  ]) {
    test(
      'messages stored while the last read of a followed answer is out are '
      'shown once it is in$name',
      () => onFakeTime(() async {
        final server =
            FakeOpenWebUiServer(nowEpochSeconds: _TestClock().nowEpochSeconds)
              ..seedChat(
                id: _chat,
                blob: _history([('Robin?', true), ('rob', false)]),
                createdAt: 1,
                updatedAt: 1,
              );
        server.runTask(_chat, 'task-1');
        final db = AppDatabase(NativeDatabase.memory());
        final web = _Web(server);
        final client = _Client(server);
        final api = ApiService(
          serverConfig: const ServerConfig(
            id: 'heron',
            name: 'Heron',
            url: 'https://heron.example.test',
          ),
          workerManager: WorkerManager(),
        );
        api.dio.httpClientAdapter = web;
        api.dio.interceptors.clear();
        final container = ProviderContainer(
          overrides: [
            ...openWebUiStorageOpenOverrides(database: db),
            isAuthenticatedProvider2.overrideWithValue(true),
            reviewerModeProvider.overrideWithValue(false),
            currentUserProvider2.overrideWithValue(
              const User(
                id: FakeOpenWebUiServer.userId,
                username: 'ada',
                email: 'ada@example.com',
                role: 'user',
              ),
            ),
            apiServiceProvider.overrideWithValue(api),
            socketServiceProvider.overrideWithValue(null),
            syncApiClientProvider.overrideWith((ref) => client),
            syncClockProvider.overrideWithValue(_TestClock()),
            isOnlineProvider.overrideWith((ref) => true),
          ],
        );
        Iterable<String> page() =>
            container.read(chatMessagesProvider).map((m) => m.content);
        try {
          container
            ..listen(syncEngineProvider, (_, _) {})
            ..listen(chatMessagesProvider, (_, _) {});
          final engine = container.read(syncEngineProvider.notifier);
          await engine.pullChatNow(_chat);
          container
              .read(activeConversationProvider.notifier)
              .set(
                withChatStorageProvenance(
                  assembleConversation(
                    (await db.chatsDao.getChat(_chat))!,
                    await db.messagesDao.getForChat(_chat),
                  ),
                  ChatStorageKind.openWebUi,
                ),
              );
          await Future<void>.delayed(const Duration(seconds: 10));
          check(container.read(chatMessagesProvider).last.isStreaming).isTrue();

          // The answer ends, and the page asks for the chat a last time.
          server
            ..saveFromTask(_chat, _history([('Robin?', true), ('robin', true)]))
            ..endTask(_chat, 'task-1');
          web.holdRead = Completer<void>();
          await web.readHeld.future;

          // Another device goes on, and this one stores it. The server dates a
          // chat in whole seconds.
          await Future<void>.delayed(const Duration(seconds: 2));
          const now = ['Robin?', 'robin', 'Wren?', 'wren'];
          server.saveFromTask(
            _chat,
            _history([for (final text in now) (text, true)]),
          );
          await engine.pullChatNow(_chat);
          check((await db.messagesDao.getForChat(_chat)).length).equals(4);
          client.offline = offline;
          web.holdRead!.complete();
          await Future<void>.delayed(const Duration(seconds: 30));
          check(page()).deepEquals(now);
        } finally {
          container.dispose();
          await Future<void>.delayed(Duration.zero);
          await db.close();
        }
      }),
    );
  }
}
