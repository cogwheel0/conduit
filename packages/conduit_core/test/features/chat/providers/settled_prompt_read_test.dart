import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2, isAuthenticatedProvider2;
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/openwebui_chat_prompt.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// The chat is read again after the server settled one of its prompts. What comes
/// is for the session that asked.
void main() {
  for (final (what, change) in <(String, void Function(ProviderContainer)?)>[
    ('nothing', null),
    ('the sign-in', (app) => app.read(_session.notifier).next()),
    ('the client', (app) => app.read(_client.notifier).next()),
  ]) {
    test('the chat read after a settled prompt is '
        '${change == null ? '' : 'not '}taken in where $what changes '
        'meanwhile', () async {
      final sync = _Sync();
      final container = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWithValue(null),
          isAuthenticatedProvider2.overrideWithValue(true),
          currentUserProvider2.overrideWithValue(
            const User(
              id: 'wren',
              username: 'wren',
              email: 'wren@example.test',
              role: 'user',
            ),
          ),
          activeServerProvider.overrideWith((ref) async => _server),
          apiServiceProvider.overrideWith((ref) => ref.watch(_client)),
          openWebUiAuthSessionEpochProvider.overrideWith(
            (ref) => ref.watch(_session),
          ),
          activeConversationProvider.overrideWith(_Open.new),
          socketServiceProvider.overrideWithValue(null),
          syncEngineProvider.overrideWith(() => sync),
        ],
      );
      addTearDown(container.dispose);
      container.read(openWebUiDatabaseAccessProvider.notifier).open();
      container
          .read(openWebUiCertifiedDatabaseServerProvider.notifier)
          .set(_server.id);
      await container.read(activeServerProvider.future);
      container.listen(chatMessagesProvider, (_, _) {});
      List<String> shown() => [
        for (final message in container.read(chatMessagesProvider))
          message.content,
      ];
      container
          .read(chatMessagesProvider.notifier)
          .setMessages(_chat(['Waiting']).messages);
      check(shown()).deepEquals(['Waiting']);

      final reading = container
          .read(chatMessagesProvider.notifier)
          .readAfterSettledPrompt(_pending);
      await sync.asked.future;
      change?.call(container);
      await pumpEventQueue();
      sync.answer.complete(_chat(['Waiting', 'Watered']));
      check(await reading).equals(change == null);
      check(shown().contains('Watered')).equals(change == null);
    });
  }
}

const _server = ServerConfig(
  id: 'heron',
  name: 'Heron',
  url: 'https://heron.example.test',
);

final _pending = OpenWebUiPendingToolPrompt(
  messageId: 'answer-1',
  callId: 'call-1',
  toolName: 'water_beds',
  prompt: const OpenWebUiComposerPrompt(
    identity: 'call-1',
    kind: OpenWebUiComposerPromptKind.toolApproval,
  ),
);

Conversation _chat(List<String> answers) => Conversation(
  id: 'chat-1',
  title: 'Garden',
  createdAt: DateTime.utc(2030),
  updatedAt: DateTime.utc(2030),
  messages: [
    for (final (index, content) in answers.indexed)
      ChatMessage(
        id: 'answer-${index + 1}',
        role: 'assistant',
        content: content,
        timestamp: DateTime.utc(2030),
      ),
  ],
);

class _Open extends ActiveConversationNotifier {
  @override
  Conversation? build() => _chat(['Waiting']);
}

class _Session extends Notifier<Object> {
  @override
  Object build() => Object();

  void next() => state = Object();
}

final _session = NotifierProvider<_Session, Object>(_Session.new);

class _Client extends Notifier<ApiService?> {
  @override
  ApiService? build() => _api();

  void next() => state = _api();

  static ApiService _api() => ApiService(
    serverConfig: _server,
    workerManager: WorkerManager(),
  );
}

final _client = NotifierProvider<_Client, ApiService?>(_Client.new);

class _Sync extends SyncEngine {
  final asked = Completer<void>();
  final answer = Completer<Conversation?>();

  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<Conversation?> pullChatNow(String chatId) {
    if (!asked.isCompleted) asked.complete();
    return answer.future;
  }
}
