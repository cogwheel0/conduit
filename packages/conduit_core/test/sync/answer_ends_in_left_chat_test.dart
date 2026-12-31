import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../support/on_fake_time.dart';

const _config = ServerConfig(
  id: 'acct-a',
  name: 'Heronry',
  url: 'http://localhost:0',
);

void main() {
  for (final (what, event, followed, saved, fetches) in [
    ('that was left', <String, Object?>{'done': true}, null, true, 1),
    // As Open WebUI does with Stream Chat Response off.
    ('that the server saves after it says so', {'done': true}, null, false, 2),
    ('that is followed here', {'done': true}, 'by its stream', true, 0),
    ('that was asked for here just now', {'done': true}, 'soon', true, 0),
    ('that writes on', {'content': 'At'}, null, true, 0),
    (
      'with another reply to come',
      {'done': true, 'has_upcoming_reply': true},
      null,
      true,
      0,
    ),
  ]) {
    test(
      'an answer in a chat $what is ${fetches > 0 ? 'fetched $fetches times, and '
                'shows Unread' : 'not fetched'}',
      () => onFakeTime(() async {
        final db = AppDatabase(NativeDatabase.memory());
        // Left at 200, two seconds after the question.
        final server = FakeOpenWebUiServer(nowEpochSeconds: () => 200)
          ..seedChat(
            id: 'c1',
            blob: {'title': 'Herons'},
            createdAt: 1,
            updatedAt: 198,
          )
          ..markChatRead('c1');
        final client = FakeSyncApiClient(server);
        final socket = SocketService(serverConfig: _config);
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
            socketServiceProvider.overrideWithValue(socket),
            apiServiceProvider.overrideWithValue(
              ApiService(serverConfig: _config, workerManager: WorkerManager()),
            ),
            conversationsProvider.overrideWithBuild((ref, _) => const []),
            syncApiClientProvider.overrideWith((ref) => client),
            isOnlineProvider.overrideWith((ref) => true),
            legacyConversationCachePurgerProvider.overrideWith(
              (ref) => () async {},
            ),
          ],
        );
        container
          ..listen(syncEngineProvider, (_, _) {})
          ..listen(activeChatsSyncProvider, (_, _) {});
        SocketEventSubscription? stream;
        try {
          await container
              .read(syncEngineProvider.notifier)
              .requestPull(reason: 'test');
          // Its page is open, and then another chat's.
          container.listen(chatMessagesProvider, (_, _) {});
          for (final id in ['c1', 'c2']) {
            container
                .read(activeConversationProvider.notifier)
                .set(
                  Conversation(
                    id: id,
                    title: 'Herons',
                    createdAt: DateTime(2026),
                    updatedAt: DateTime(2026),
                  ),
                );
            await pumpEventQueue();
            check(socket.followsChat('c1')).equals(id == 'c1');
          }
          if (followed == 'soon') {
            // Its request is out: its stream comes with the reply to that.
            socket.startBuffering('c1', messageId: 'm2');
          } else if (followed != null) {
            stream = socket.addChatEventHandler(
              conversationId: 'c1',
              handler: (_, _) {},
            );
          }
          Future<bool> unread() async {
            final chat = (await db.chatsDao.getChat('c1'))!;
            return chat.updatedAt > chat.lastReadAt!;
          }

          check(await unread()).isFalse();
          final before = client.chatFetchStarts.length;

          void answer({required bool done}) => server.seedChat(
            id: 'c1',
            blob: {
              'title': 'Herons',
              'history': {
                'currentId': 'm2',
                'messages': {
                  'm2': {
                    'id': 'm2',
                    'role': 'assistant',
                    'content': done ? 'At dawn.' : '',
                    'done': done,
                  },
                },
              },
            },
            createdAt: 1,
            updatedAt: done ? 214 : 198,
            lastReadAt: 200,
          );
          Future<void> say(String type, Map<String, Object?> data) {
            socket.debugHandleChatEvent({
              'chat_id': 'c1',
              'message_id': 'm2',
              'data': {'type': type, 'data': data},
            });
            return pumpEventQueue();
          }

          answer(done: saved);
          await say('chat:completion', event);
          check(client.chatFetchStarts.length - before)
              .equals(fetches.clamp(0, 1));
          answer(done: true);
          // Its task is over, and later another's.
          for (var i = 0; i < 2; i++) {
            await say('chat:active', {'active': false});
            check(client.chatFetchStarts.length - before).equals(fetches);
          }
          check(await unread()).equals(fetches > 0);
        } finally {
          stream?.dispose();
          container.dispose();
          socket.dispose();
          await Future<void>.delayed(Duration.zero);
          await db.close();
        }
      }),
    );
  }
}
