@TestOn('vm')
library;

import 'dart:io';

import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart' show MessageBlockKind;
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/message_blocks.dart';
import 'package:test/test.dart';

import 'support/core.dart';

void main() {
  test('a saved chat shows no header value an error quotes', () async {
    const key = 'tide-table-9f3k2';
    final workers = WorkerManager();
    addTearDown(workers.dispose);
    final folder = Directory.systemTemp.createTempSync('saved-chat-error');
    addTearDown(() => folder.deleteSync(recursive: true));
    final runtime = await startTestCore(
      folder,
      overrides: [
        apiServiceProvider.overrideWithValue(
          ApiService(
            serverConfig: const ServerConfig(
              id: 'study',
              name: 'Study',
              url: 'http://localhost:0',
              customHeaders: {'X-Gate': key},
            ),
            workerManager: workers,
          ),
        ),
        loadConversationProvider.overrideWith(
          (ref, id) async => Conversation(
            id: id,
            title: 'Tides',
            createdAt: DateTime(2026),
            updatedAt: DateTime(2026),
            messages: [
              ChatMessage(
                id: 'a1',
                role: 'assistant',
                content: '',
                timestamp: DateTime(2026),
                error: ChatMessageError(
                  content: 'No model for $key.',
                  failure: AnswerFailure(AnswerErrorCode.modelUnavailable),
                ),
              ),
            ],
          ),
        ),
      ],
    );
    addTearDown(runtime.dispose);
    final chat = await ChatsService(runtime.container).get('chat-a');
    final block = chat!.messages.single.blocks.single;
    expect(block.type, 'failure.modelUnavailable');
    expect(block.errorName, 'Study');
    expect(block.serverWords, 'No model for [REDACTED].');
    expect(block.error, isNot(contains(key)));
  });

  test('a failed answer names its connection, but for a provider of no known '
      'kind', () {
    for (final (kind, name, shown) in const [
      ('Ollama', 'Home Ollama', 'Home Ollama'),
      ('Ollama', null, 'Ollama'),
      (AnswerSource.genericKind, null, null),
    ]) {
      final block = MessageBlocks()
          .forMessage(
            ChatMessage(
              id: 'a1',
              role: 'assistant',
              content: '',
              timestamp: DateTime(2026),
              error: answerErrorFor(
                AnswerErrorCode.unreachable,
                AnswerSource(kind, name: name),
              ),
            ),
          )
          .firstWhere((b) => b.kind == MessageBlockKind.error);
      expect((block.type, block.errorName), ('failure.unreachable', shown));
    }
  });
}
