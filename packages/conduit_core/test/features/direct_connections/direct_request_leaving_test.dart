import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

/// Keeps what reaches it, and answers nothing.
final class _Wire implements HttpClientAdapter {
  _Wire(this.log);

  final List<String> log;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    log.add('request');
    throw DioException.connectionError(
      requestOptions: options,
      reason: 'no route',
    );
  }

  @override
  void close({bool force = false}) {}
}

/// An adapter says that a request leaves as it does, and never of one it turned
/// down itself or that was stopped before: a temporary chat counts as told to
/// the connection from then on.
void main() {
  DirectConnectionProfile at(
    String adapter, {
    String url = 'https://reef.example.test/v1',
    DirectOpenAiApiMode mode = DirectOpenAiApiMode.chatCompletions,
  }) => DirectConnectionProfile(
    id: 'reef',
    name: 'Reef',
    adapterKey: adapter,
    baseUrl: url,
    apiKey: 'invented',
    openAiApiMode: mode,
  );
  final tools = DirectToolRuntime(
    definitions: const [],
    requestApproval: (_, _, _) => throw StateError('not asked'),
    execute: (_, _) => throw StateError('not run'),
  );
  final requests = {
    'Ollama': (at(kOllamaAdapterKey), null, false),
    'Chat Completions': (at(kOpenAiCompatibleAdapterKey), null, false),
    'Chat Completions with tools': (
      at(kOpenAiCompatibleAdapterKey),
      tools,
      false,
    ),
    'Responses': (
      at(kOpenAiCompatibleAdapterKey, mode: DirectOpenAiApiMode.responses),
      null,
      false,
    ),
    'an OpenRouter picture': (
      at(kOpenAiCompatibleAdapterKey, url: 'https://openrouter.ai/api/v1'),
      null,
      true,
    ),
  };

  for (final MapEntry(key: name, value: (profile, runtime, picture))
      in requests.entries) {
    for (final (how, refused, stopped) in [
      ('leaves', false, false),
      ('is turned down', true, false),
      ('is stopped', false, true),
    ]) {
      test('a request to $name that $how', () async {
        final log = <String>[];
        Dio dio(DirectConnectionProfile _) =>
            Dio(BaseOptions(baseUrl: '${profile.baseUrl}/'))
              ..httpClientAdapter = _Wire(log);
        final DirectProviderAdapter adapter =
            profile.adapterKey == kOllamaAdapterKey
            ? OllamaAdapter(dioFactory: dio, closeClients: false)
            : OpenAiCompatibleAdapter(dioFactory: dio, closeClients: false);
        final run = adapter.startCompletion(
          profile,
          DirectCompletionRequest(
            remoteModelId: 'tides',
            messages: [
              DirectChatMessage.text(role: 'user', text: 'High tide?'),
            ],
            tools: runtime,
            enableImageGeneration: picture,
            parameters: {
              if (refused) 'tools': const ['tide_table'],
            },
            onLeaving: () => log.add('leaving'),
          ),
        );
        if (stopped) await run.cancel();
        await run.events.drain<void>();
        await run.done;
        if (refused || stopped) {
          check(log).isEmpty();
        } else {
          check(log.first).equals('leaving');
          check(log).contains('request');
        }
      });
    }
  }
}
