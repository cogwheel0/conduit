import 'package:checks/checks.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/openwebui_waiting_forms.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/answering_chats.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing/openwebui_storage_overrides.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Listeners told of a new session in the middle of a refresh, with the socket
/// due for a new value already. As in the app, it follows the session through
/// a provider in between: reading it there builds it twice, which a debug
/// build refuses. It then refreshes no provider any more.
void main() {
  setUp(() {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
  });

  void nothing(ProviderContainer _) {}
  for (final (name, start, before)
      in <
        (
          String,
          void Function(ProviderContainer),
          void Function(ProviderContainer),
        )
      >[
    (
      'an open chat',
      (container) {
        container.read(activeConversationProvider.notifier).set(
          Conversation(
            id: 'chat-1',
            title: 'Tide tables',
            createdAt: DateTime(2026),
            updatedAt: DateTime(2026),
          ),
        );
        container.listen(chatMessagesProvider, (_, _) {});
      },
      nothing,
    ),
    // Due for a reply begun here before the new session empties the list it
    // follows too.
    (
      'the chats that are answering',
      (container) => container
        ..listen(answeringChatIdsProvider, (_, _) {})
        ..listen(activeChatsSyncProvider, (_, _) {}),
      (container) {
        container.read(activeChatIdsProvider.notifier).setActive('chat-1');
        container.read(answeringHereChatsProvider.notifier).hold('$_holds');
        _holds++;
      },
    ),
    (
      'the chats whose forms wait',
      (container) => container.listen(openWebUiWaitingFormsProvider, (_, _) {}),
      nothing,
    ),
  ]) {
    test('$name: a new session reaches the socket once in a refresh', () async {
      final between = Provider<Object>((ref) {
        ref.watch(openWebUiAuthSessionEpochProvider);
        return Object();
      });
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          ...openWebUiStorageOpenOverrides(),
          currentUserProvider2.overrideWith(
            (ref) => User(
              id: 'user-${ref.watch(_session)}',
              username: 'ada',
              email: 'ada@example.test',
              role: 'user',
            ),
          ),
          openWebUiAuthSessionEpochProvider.overrideWith((ref) {
            ref.watch(currentUserProvider2);
            return Object();
          }),
          activeServerProvider.overrideWith((ref) => _server),
          apiServiceProvider.overrideWith((ref) {
            final api = ApiService(
              serverConfig: _server,
              workerManager: WorkerManager(),
            );
            ref.onDispose(api.dispose);
            return api;
          }),
          socketServiceProvider.overrideWith((ref) {
            ref
              ..watch(_due)
              ..watch(between);
            return null;
          }),
        ],
      );
      addTearDown(container.dispose);
      start(container);
      container.listen(socketServiceProvider, (_, _) {});
      await pumpEventQueue();

      // Built again, what follows the session hears of it after the listener.
      for (var i = 1; i < 4; i++) {
        before(container);
        container.read(_due.notifier).next();
        container.read(_session.notifier).next();
        await pumpEventQueue();
        // Still refreshed without being read.
        check(container.read(currentUserProvider2)!.id).equals('user-$i');
      }
    });
  }
}

var _holds = 0;

final _session = NotifierProvider<_Count, int>(_Count.new);

/// Has the socket due before the new session reaches it.
final _due = NotifierProvider<_Count, int>(_Count.new);

class _Count extends Notifier<int> {
  @override
  int build() => 0;

  void next() => state++;
}

const _server = ServerConfig(
  id: 'server-1',
  name: 'Harbour',
  url: 'https://harbour.invalid',
);
