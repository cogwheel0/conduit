import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_model_choice.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// Holds each save of a model list until the test answers it.
final class _Api extends ApiService {
  _Api()
    : super(
        serverConfig: const ServerConfig(
          id: 'marsh',
          name: 'Marsh',
          url: 'https://marsh.example',
        ),
        workerManager: WorkerManager(),
      );

  final asked = <String>[];
  final answer = Completer<void>();

  @override
  Future<void> updateConversation(
    String id, {
    String? title,
    String? systemPrompt,
    List<String>? models,
    ApiAuthSnapshot? authSnapshot,
  }) {
    asked.add(id);
    return answer.future;
  }
}

class _NoChat extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

void main() {
  for (final (what, waits, end) in [
    ('fails', ChatModelSaveQueue.modelSaveRetryWaits, false),
    ('fails for the last time', const <Duration>[], false),
    ('is taken', ChatModelSaveQueue.modelSaveRetryWaits, true),
  ]) {
    test('a save that $what once the app is closed ends the queue, with '
        'another chat\'s list left in it', () async {
      final before = ChatModelSaveQueue.modelSaveRetryWaits;
      ChatModelSaveQueue.modelSaveRetryWaits = waits;
      addTearDown(() => ChatModelSaveQueue.modelSaveRetryWaits = before);
      final api = _Api();
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWithValue(api),
          appDatabaseProvider.overrideWithValue(null),
          currentUserProvider2.overrideWithValue(null),
          openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
          activeConversationProvider.overrideWith(_NoChat.new),
          isChatStreamingProvider.overrideWithValue(false),
        ],
      );
      final queue = container.read(chatModelSaveQueueProvider.notifier);
      final saving = queue.save('herons', const ['gpt-5']);
      unawaited(queue.save('egrets', const ['gpt-5']));
      await pumpEventQueue();
      check(api.asked).deepEquals(['herons']);

      container.dispose();
      end
          ? api.answer.complete()
          : api.answer.completeError(StateError('the connection closed'));
      await saving;
      check(api.asked).deepEquals(['herons']);
    });
  }
}
