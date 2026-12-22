import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

const _refusal = FileRefusal(FileRefusalReason.attachedElsewhere);

/// A Hermes that is given a file it was not handed on this connection.
class _Refusing extends HermesApiService {
  _Refusing()
    : super(
        config: const HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example.test',
          apiKey: 'k',
        ),
        dio: Dio(),
      );

  @override
  Future<String> createRun({
    required String input,
    String? sessionId,
    String? instructions,
    String? previousResponseId,
    List<Map<String, dynamic>>? conversationHistory,
    CancelToken? cancelToken,
  }) async => throw const HermesChatInputException(_refusal);
}

void main() {
  test('an answer refused for a file stores why', () async {
    var message = ChatMessage(
      id: 'm',
      role: 'assistant',
      content: '',
      timestamp: DateTime.utc(2026),
    );
    await dispatchHermesRun(
      service: _Refusing(),
      registry: HermesRunRegistry(),
      assistantMessageId: message.id,
      input: 'What does the picture show?',
      appendContent: (_) {},
      appendStatus: (_) {},
      updateMessage: (update) => message = update(message),
      finishStreaming: () {},
      completeStreamingUi: () {},
    );
    expect(message.error?.content, fileRefusalStoredText(_refusal));
  });
}
