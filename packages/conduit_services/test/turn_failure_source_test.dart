import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart'
    show HermesDesktopRpcException;
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show kHermesTransport;
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_transport.dart'
    show kLibreChatTransport;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/chat_completion_transport.dart'
    show ChatCompletionHttpException;
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_services/src/model_refusals.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// What each backend is sent, none of it shaped like a key.
const _token = 'tern-over-the-pier';
const _header = 'heron-at-the-gate';

const _harbour = ServerConfig(
  id: 'home',
  name: 'Harbour',
  url: 'https://owui.example',
  customHeaders: {'X-Gate': _header},
);

final _attic = DirectConnectionProfile(
  id: 'attic',
  name: 'Attic',
  adapterKey: kOllamaAdapterKey,
  baseUrl: 'http://attic.example',
  apiKey: _token,
  customHeaders: const {'X-Gate': _header},
);

final class _Hermes extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    name: 'Night desk',
    baseUrl: 'https://hermes.example',
    apiKey: _token,
    sessionKey: _header,
  );
}

final class _Listed extends Models {
  @override
  Future<List<Model>> build() async => const [];
}

/// A turn that failed says the same of it to the window as in its answer: who
/// it was asked of, by the name the person gave them, and their words without
/// what the app sent them.
void main() {
  const said = 'Not for $_token through $_header today.';
  for (final (backend, transport, modelId, name, refusal)
      in <(String, String?, String, String, Object)>[
        (
          'Open WebUI',
          null,
          'kiln',
          'Harbour',
          const ChatCompletionHttpException(400, said),
        ),
        (
          'a Direct connection',
          kDirectTransport,
          DirectModelId.encode('attic', 'kiln'),
          'Attic',
          const DirectProviderException(
            said,
            failure: DirectFailure(AnswerErrorCode.refused, words: said),
          ),
        ),
        (
          'Hermes',
          kHermesTransport,
          'hermes:agent:desk',
          'Night desk',
          const HermesDesktopRpcException(said, code: 4000),
        ),
        (
          'LibreChat',
          kLibreChatTransport,
          'librechat:Ollama:kiln',
          'Reading room',
          const LibreChatApiException(
            message: said,
            statusCode: 400,
            said: true,
          ),
        ),
      ]) {
    test('$backend is named, and its words filtered, as in the answer', () {
      final api = ApiService(
        serverConfig: _harbour,
        workerManager: WorkerManager(),
        authToken: _token,
      );
      addTearDown(api.dispose);
      const server = LibreChatServer(
        baseUrl: 'https://chat.example',
        customHeaders: {'X-Gate': _header, 'X-Key': _token},
      );
      final client = LibreChatHttpClient(server: server);
      addTearDown(client.close);
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(false),
          socketServiceProvider.overrideWithValue(null),
          apiServiceProvider.overrideWithValue(api),
          activeServerProvider.overrideWithValue(const AsyncData(_harbour)),
          modelsProvider.overrideWith(_Listed.new),
          hermesConfigProvider.overrideWith(_Hermes.new),
          hermesApiServiceProvider.overrideWithValue(null),
          libreChatApiServiceProvider.overrideWithValue(
            LibreChatApiService(client),
          ),
          activeLibreChatAccountProvider.overrideWithValue(
            const LibreChatAccount(
              id: 'reader',
              server: server,
              userId: 'u1',
              serverTitle: 'Reading room',
            ),
          ),
          effectiveDirectConnectionProfilesProvider.overrideWithValue(
            AsyncData([_attic]),
          ),
        ],
      );
      addTearDown(container.dispose);
      final source = answerSourceOfTurn(
        container,
        chat: null,
        modelId: modelId,
      );
      for (final error in [
        refusal,
        DioException.connectionError(
          requestOptions: RequestOptions(path: '/chat'),
          reason: said,
        ),
      ]) {
        final notifier = container.read(chatMessagesProvider.notifier)
          ..setMessages([
            ChatMessage(
              id: 'a1',
              role: 'assistant',
              content: '',
              model: modelId,
              timestamp: DateTime.utc(2026),
              isStreaming: true,
              metadata: {'transport': ?transport},
            ),
          ])
          ..failLastStreamingAssistant(error, persistTurn: false);
        final answer = container.read(chatMessagesProvider).single.error!;
        final args = {
          'detail': failureDetail(error, source: source),
          ...answerFailureArgs(error, source: source),
        };
        check(because: '$error', args)
          ..['name'].equals(name)
          ..['name'].equals(answer.failure!.name!)
          ..['failure'].equals(answer.failure!.known!.name);
        check(args['words']).equals(answer.failure!.words);
        for (final text in [...args.values, answer.content!]) {
          check(text)
            ..not((it) => it.contains(_token))
            ..not((it) => it.contains(_header));
        }
        notifier.clearMessages();
      }
    });
  }
}
