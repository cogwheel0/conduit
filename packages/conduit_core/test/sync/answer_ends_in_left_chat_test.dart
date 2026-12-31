import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/answering_chats.dart';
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

ProviderContainer _container(
  AppDatabase db,
  FakeSyncApiClient client,
  SocketService socket,
) => ProviderContainer(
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
    legacyConversationCachePurgerProvider.overrideWith((ref) => () async {}),
  ],
);

void main() {
  for (final (what, event, followed, saved, fetches)
      in <(String, Map<String, Object?>, String?, bool, int)>[
        ('that was left', {'done': true}, null, true, 1),
        (
          'that was left, an error,',
          {'error': 'No model.', 'done': true},
          null,
          true,
          1,
        ),
        // The answer goes on, and says so itself once it is over.
        ('with an error on the way', {'error': 'No tool.'}, null, true, 0),
        // As Open WebUI does with Stream Chat Response off.
        (
          'that the server saves after it says so',
          {'done': true},
          null,
          false,
          2,
        ),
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
        final container = _container(db, client, socket);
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
          // As the question was sent from here.
          container.read(activeChatIdsProvider.notifier).setActive('c1');
          bool turning() =>
              container.read(answeringChatIdsProvider).contains('c1');
          check(turning()).isTrue();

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
          await say(
            event.containsKey('error')
                ? 'chat:message:error'
                : 'chat:completion',
            event,
          );
          check(client.chatFetchStarts.length - before)
              .equals(fetches.clamp(0, 1));
          // Its row says Unread now, though the server may still make its title.
          check(turning()).equals(!saved || fetches == 0);
          check(container.read(activeChatIdsProvider)).contains('c1');
          answer(done: true);
          // Its task is over, and later another's.
          for (var i = 0; i < 2; i++) {
            await say('chat:active', {'active': false});
            check(client.chatFetchStarts.length - before).equals(fetches);
          }
          check(turning()).isFalse();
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

  for (final (what, other, turns) in [
    ('none', null, false),
    ('one that is over too', true, false),
    ('one still on its way', false, true),
  ]) {
    test(
      'an answer that failed ends the row of the chat that was left, with '
      'another answer: $what',
      () => onFakeTime(() async {
        final db = AppDatabase(NativeDatabase.memory());
        Map<String, Object?> reply(String id, {required bool done}) => {
          'id': id,
          'role': 'assistant',
          'content': '',
          'done': done,
          if (id == 'm2' && done)
            'error': {
              'content': {'detail': 'Closed.'},
            },
        };
        // Left at 200, two seconds after the question.
        final server = FakeOpenWebUiServer(nowEpochSeconds: () => 200);
        void answers({required bool done}) => server.seedChat(
          id: 'c1',
          blob: {
            'title': 'Herons',
            'history': {
              'currentId': 'm2',
              'messages': {
                'm2': reply('m2', done: done),
                if (other != null) 'm3': reply('m3', done: other),
              },
            },
          },
          createdAt: 1,
          updatedAt: done ? 214 : 198,
          lastReadAt: 200,
        );
        final socket = SocketService(serverConfig: _config);
        final container = _container(db, FakeSyncApiClient(server), socket)
          ..listen(syncEngineProvider, (_, _) {})
          ..listen(activeChatsSyncProvider, (_, _) {});
        try {
          answers(done: false);
          await container
              .read(syncEngineProvider.notifier)
              .requestPull(reason: 'test');
          final active = container.read(activeChatIdsProvider.notifier)
            ..setActive('c1');
          bool turning() =>
              container.read(answeringChatIdsProvider).contains('c1');
          Future<void> say(String type, Map<String, Object?> data) {
            socket.debugHandleChatEvent({
              'chat_id': 'c1',
              'message_id': 'm2',
              'data': {'type': type, 'data': data},
            });
            return pumpEventQueue();
          }

          // As Open WebUI 0.14.3 tells it: the error doesn't end the answer.
          await say('chat:completion', {
            'error': {'detail': 'Closed.'},
          });
          check(turning()).isTrue();
          answers(done: true);
          await say('chat:completion', {'done': true, 'output': <Object?>[]});
          final chat = (await db.chatsDao.getChat('c1'))!;
          check(chat.updatedAt).isGreaterThan(chat.lastReadAt!);
          check(turning()).equals(turns);
          // The next question there, from any device.
          active.started('c1');
          check(turning()).isTrue();
          await say('chat:active', {'active': false});
          check(turning()).isFalse();
        } finally {
          container.dispose();
          socket.dispose();
          await Future<void>.delayed(Duration.zero);
          await db.close();
        }
      }),
    );
  }
}
